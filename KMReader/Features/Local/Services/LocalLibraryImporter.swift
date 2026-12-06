//
// LocalLibraryImporter.swift
//
//

import Foundation
import UniformTypeIdentifiers

@MainActor
@Observable
final class LocalLibraryImporter {
  static let shared = LocalLibraryImporter()

  enum FileImportResult {
    case imported(Book)
    case duplicate
    case failed
  }

  struct FileImportOutcome {
    let url: URL
    let result: FileImportResult
  }

  /// Shared content types for local book imports (CBZ, CBR, ZIP, RAR, EPUB, PDF).
  static var allowedImportContentTypes: [UTType] {
    let candidates: [UTType?] = [
      .pdf,
      .epub,
      .zip,
      UTType("com.kmworks.kmreader.cbz"),
      UTType("com.kmworks.kmreader.cbr"),
      UTType("com.rarlab.rar-archive"),
      UTType(filenameExtension: "cbz"),
      UTType(filenameExtension: "cbr"),
    ]
    var seen = Set<String>()
    return candidates.compactMap { $0 }.filter { seen.insert($0.identifier).inserted }
  }

  private(set) var isImporting = false
  private(set) var importedCount = 0
  private(set) var totalCount = 0

  private var activeImportTask: Task<[FileImportOutcome], Never>?
  private var queuedBatchCount = 0
  private let logger = AppLogger(.offline)

  private init() {}

  /// Serializes import batches: a batch requested while another import is
  /// running waits for it instead of being dropped.
  @discardableResult
  func importFiles(from urls: [URL]) async -> [Book] {
    let outcomes = await importFilesWithResults(from: urls)
    return outcomes.compactMap { outcome in
      if case .imported(let book) = outcome.result { return book }
      return nil
    }
  }

  @discardableResult
  func importFilesWithResults(from urls: [URL]) async -> [FileImportOutcome] {
    guard !urls.isEmpty else { return [] }
    let previous = activeImportTask
    queuedBatchCount += 1
    isImporting = true

    let task = Task { @MainActor [weak self] () -> [FileImportOutcome] in
      if let previous {
        _ = await previous.value
      }
      guard let self else { return [] }
      defer {
        self.queuedBatchCount -= 1
        if self.queuedBatchCount == 0 {
          self.isImporting = false
        }
      }
      return await self.performImport(urls)
    }
    activeImportTask = task
    let outcomes = await withTaskCancellationHandler {
      await task.value
    } onCancel: {
      task.cancel()
    }
    if activeImportTask == task {
      activeImportTask = nil
    }
    return outcomes
  }

  private func performImport(_ urls: [URL]) async -> [FileImportOutcome] {
    importedCount = 0
    totalCount = urls.count
    guard !Task.isCancelled else {
      return urls.map { FileImportOutcome(url: $0, result: .failed) }
    }

    do {
      try await LocalInstanceService.ensureLocalInstance()
      // Joins any in-flight initial scan instead of forcing a second full scan.
      await LocalLibraryReconciler.shared.reconcileIfNeeded()
      if !AppConfig.current.isLocal {
        // Komga sessions never retain linked-folder security scopes.
        await LocalFolderAccessManager.shared.releaseAll()
      }
    } catch {
      ErrorManager.shared.alert(error: error)
      return urls.map { FileImportOutcome(url: $0, result: .failed) }
    }

    guard let database = try? await DatabaseOperator.database() else {
      ErrorManager.shared.alert(
        error: AppErrorType.storageNotConfigured(
          message: String(localized: "Local library storage is unavailable.")))
      return urls.map { FileImportOutcome(url: $0, result: .failed) }
    }
    var outcomes: [FileImportOutcome] = []
    var imported: [Book] = []
    var failures: [String] = []
    var reservedPaths = Set<String>()

    for url in urls {
      if Task.isCancelled { break }
      do {
        let result = try await importSingleFile(
          url, database: database, reservedPaths: &reservedPaths)
        outcomes.append(FileImportOutcome(url: url, result: result))
        if case .imported(let book) = result {
          imported.append(book)
        }
      } catch is CancellationError {
        break
      } catch {
        logger.error("❌ Failed to import \(url.lastPathComponent): \(error.diagnosticDescription)")
        outcomes.append(FileImportOutcome(url: url, result: .failed))
        failures.append(url.lastPathComponent)
      }
      importedCount += 1
    }

    if !imported.isEmpty {
      let instanceId = LocalInstance.instanceId
      await ContentProjectionNotifier.postBooksAndSeriesDidChange(
        bookIds: imported.map(\.id),
        instanceId: instanceId,
        reason: .content
      )
      await SyncService.postSidebarProjectionDidChange(instanceId: instanceId)
      await DashboardSectionRefreshNotifier.postAll(
        source: .manual, reason: "Local books imported")
    }

    guard !Task.isCancelled else { return outcomes }

    if !failures.isEmpty {
      ErrorManager.shared.notify(
        message: String(localized: "Failed to import \(failures.count) of \(urls.count) files.")
      )
    } else if imported.isEmpty {
      ErrorManager.shared.notify(message: String(localized: "No new books to import."))
    } else {
      ErrorManager.shared.notify(
        message: String(localized: "Imported \(imported.count) books.")
      )
    }

    return outcomes
  }

  private func importSingleFile(
    _ url: URL,
    database: DatabaseOperator,
    reservedPaths: inout Set<String>
  ) async throws -> FileImportResult {
    let outcome = try await LocalBookImportWorker.prepareImport(from: url, database: database)
    switch outcome {
    case .duplicate:
      logger.info("⏭️ Skipping duplicate local book: \(url.lastPathComponent)")
      return .duplicate

    case .prepared(let prepared):
      if let book = try await LocalLibraryReconciler.shared.commitImport(
        prepared, reservedPaths: &reservedPaths)
      {
        return .imported(book)
      }
      return .duplicate
    }
  }
}
