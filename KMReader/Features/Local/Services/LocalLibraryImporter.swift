//
// LocalLibraryImporter.swift
//
//

import CryptoKit
import Foundation

@MainActor
@Observable
final class LocalLibraryImporter {
  private(set) var isImporting = false
  private(set) var importedCount = 0
  private(set) var totalCount = 0

  private let logger = AppLogger(.offline)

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
    let accessing = url.startAccessingSecurityScopedResource()
    defer {
      if accessing {
        url.stopAccessingSecurityScopedResource()
      }
    }

    let ext = url.pathExtension.lowercased()
    guard ["cbz", "cbr", "zip", "rar", "pdf"].contains(ext) else {
      throw AppErrorType.operationFailed(
        message: "Unsupported file format: \(ext.isEmpty ? url.lastPathComponent : ext)")
    }

    let partialHash = try Self.partialHash(for: url)
    if await database.fetchLocalBookFileByHash(
      instanceId: LocalInstance.instanceId, partialHash: partialHash) != nil
    {
      logger.info("⏭️ Skipping duplicate local book: \(url.lastPathComponent)")
      return nil
    }

    let root = try BookStorageLayout.localLibraryDirectory()
    let bookId = UUID().uuidString
    let destination =
      ext.isEmpty
      ? root.appendingPathComponent(bookId)
      : root.appendingPathComponent(bookId).appendingPathExtension(ext)

    try FileManager.default.copyItem(at: url, to: destination)

    let metadata: ExtractedLocalBookMetadata
    do {
      metadata = try await LocalMetadataExtractor.extract(
        from: destination,
        fallbackTitle: url.lastPathComponent
      )
    } catch {
      try? FileManager.default.removeItem(at: destination)
      throw error
    }

    let attributes = try? FileManager.default.attributesOfItem(atPath: destination.path)
    let fileSize = (attributes?[.size] as? NSNumber)?.int64Value ?? 0
    let fileMtime = attributes?[.modificationDate] as? Date

    return try await LocalCatalogWriter.upsertOneshot(
      bookId: bookId,
      fileName: url.lastPathComponent,
      fileSize: fileSize,
      fileMtime: fileMtime,
      relativePath: destination.lastPathComponent,
      partialHash: partialHash,
      metadata: metadata
    )
  }

  /// Fast content fingerprint (size + first/last 64 KiB) so multi-hundred-MB
  /// archives do not need a full read during import.
  nonisolated static func partialHash(for fileURL: URL) throws -> String {
    let attributes = try FileManager.default.attributesOfItem(atPath: fileURL.path)
    let size = (attributes[.size] as? NSNumber)?.int64Value ?? 0
    let chunkSize = 64 * 1024

    let handle = try FileHandle(forReadingFrom: fileURL)
    defer { try? handle.close() }

    let head = try handle.read(upToCount: chunkSize) ?? Data()
    var tail = Data()
    if size > Int64(chunkSize) {
      try handle.seek(toOffset: UInt64(size - Int64(chunkSize)))
      tail = try handle.read(upToCount: chunkSize) ?? Data()
    }

    var hasher = SHA256()
    hasher.update(data: Data("\(size):".utf8))
    hasher.update(data: head)
    hasher.update(data: tail)
    return hasher.finalize().map { String(format: "%02x", $0) }.joined()
  }
}
