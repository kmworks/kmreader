//
// LocalLibraryImporter.swift
//
//

import Foundation
import GRDB

@MainActor
@Observable
final class LocalLibraryImporter {
  static let shared = LocalLibraryImporter()

  private(set) var isImporting = false
  private(set) var importedCount = 0
  private(set) var totalCount = 0

  private let logger = AppLogger(.offline)
  private init() {}

  /// Copies user-picked files into `Documents/LocalLibrary/`, extracts metadata,
  /// and writes them into the local GRDB catalog. Returns the imported books.
  @discardableResult
  func importFiles(from urls: [URL]) async -> [Book] {
    guard !urls.isEmpty, !isImporting else { return [] }

    isImporting = true
    importedCount = 0
    totalCount = urls.count
    defer { isImporting = false }

    do {
      try await LocalInstanceService.ensureLocalInstance()
      await LocalLibraryReconciler.shared.reconcileIfNeeded(force: true)
    } catch {
      ErrorManager.shared.alert(error: error)
      return []
    }

    guard let database = try? await DatabaseOperator.database() else {
      ErrorManager.shared.alert(error: APIError.noServer)
      return []
    }
    var imported: [Book] = []
    var failures: [String] = []

    for url in urls {
      if Task.isCancelled { break }
      do {
        if let book = try await importSingleFile(url, database: database) {
          imported.append(book)
        }
      } catch is CancellationError {
        break
      } catch {
        logger.error("❌ Failed to import \(url.lastPathComponent): \(error.diagnosticDescription)")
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

    return imported
  }

  private func importSingleFile(
    _ url: URL,
    database: DatabaseOperator
  ) async throws -> Book? {
    let outcome = try await LocalBookImportWorker.prepareImport(from: url, database: database)
    switch outcome {
    case .duplicate:
      logger.info("⏭️ Skipping duplicate local book: \(url.lastPathComponent)")
      return nil

    case .prepared(let prepared):
      do {
        let book = try await LocalCatalogWriter.upsertOneshot(
          bookId: prepared.bookId,
          fileName: prepared.sourceFileName,
          fileSize: prepared.fileSize,
          fileMtime: prepared.fileMtime,
          relativePath: prepared.destination.lastPathComponent,
          partialHash: prepared.partialHash,
          fullHash: prepared.fullHash,
          metadata: prepared.metadata
        )
        return book
      } catch let error as DatabaseError where error.resultCode == .SQLITE_CONSTRAINT {
        let existing = try? await database.fetchLocalBookFileByPath(
          instanceId: LocalInstance.instanceId,
          relativePath: prepared.destination.lastPathComponent
        )
        if existing?.bookId == prepared.bookId {
          // A concurrent reconcile already adopted this copy; keep the file.
          return await database.fetchBook(id: prepared.bookId)
        }
        try? FileManager.default.removeItem(at: prepared.destination)
        logger.info("⏭️ Skipping concurrently imported local file: \(prepared.sourceFileName)")
        return nil
      } catch {
        try? FileManager.default.removeItem(at: prepared.destination)
        throw error
      }
    }
  }
}
