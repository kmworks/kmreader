//
// LocalInstanceService.swift
//
//

import Foundation
import GRDB

/// Owns the built-in, server-less local instance and its default managed library.
nonisolated enum LocalInstanceService {
  private static let logger = AppLogger(.auth)
  private static let supportedExtensions: Set<String> = ["cbz", "cbr", "zip", "rar", "pdf"]

  /// Idempotently creates the local instance, default library, and managed source,
  /// then reconciles `Documents/LocalLibrary/` with GRDB.
  @discardableResult
  static func ensureLocalInstance() async throws -> ServerDisplayItem {
    let database = try await DatabaseOperator.database()
    let displayName = String(localized: "On My Device")
    let isNewInstance = try await database.read { db in
      try KomgaInstance.fetchOne(db, key: LocalInstance.id) == nil
    }

    try await database.write { db in
      var instance =
        try KomgaInstance.fetchOne(db, key: LocalInstance.id)
        ?? KomgaInstance(
          id: LocalInstance.id,
          name: displayName,
          serverURL: "",
          username: "local",
          authToken: "",
          isAdmin: false
        )
      instance.name = displayName
      instance.serverURL = ""
      instance.authToken = ""
      instance.isAdmin = false
      if isNewInstance {
        instance.lastUsedAt = Date()
      }
      try instance.save(db)

      let existingLibrary =
        try KomgaLibrary
        .filter(
          Column("instance_id") == LocalInstance.instanceId
            && Column("library_id") == LocalInstance.defaultLibraryId
        )
        .fetchOne(db)
      if existingLibrary == nil {
        var library = KomgaLibrary(
          instanceId: LocalInstance.instanceId,
          libraryId: LocalInstance.defaultLibraryId,
          name: displayName,
          fileSize: 0,
          booksCount: 0,
          seriesCount: 0,
          sidecarsCount: 0
        )
        try library.save(db)
      }

      if try LocalSource.fetchOne(
        db,
        key: ["instance_id": LocalInstance.instanceId, "library_id": LocalInstance.defaultLibraryId]
      ) == nil {
        var source = LocalSource(
          instanceId: LocalInstance.instanceId,
          libraryId: LocalInstance.defaultLibraryId,
          kind: .managed,
          displayPath: BookStorageLayout.localLibraryDirectoryURL().path
        )
        try source.save(db)
      }
    }

    try await reconcileManagedFiles(database: database)

    guard let item = try await database.fetchServerDisplayItem(instanceId: LocalInstance.instanceId) else {
      throw AppErrorType.unknown(message: "Failed to load local library instance.")
    }
    logger.info("✅ Local instance ready")
    return item
  }

  /// Ensures the local instance exists and switches the active session to it.
  @MainActor
  static func enterLocalLibrary(authViewModel: AuthViewModel) async -> Bool {
    do {
      let item = try await ensureLocalInstance()
      return await authViewModel.switchTo(instance: item)
    } catch {
      ErrorManager.shared.alert(error: error)
      return false
    }
  }

  /// Re-adopts managed files left unmapped by a database reset and prunes
  /// catalog rows whose original was removed or renamed in the Files app.
  private static func reconcileManagedFiles(database: DatabaseOperator) async throws {
    let instanceId = LocalInstance.instanceId
    let libraryId = LocalInstance.defaultLibraryId
    let root = BookStorageLayout.localLibraryDirectoryURL()
    let fileManager = FileManager.default

    let existingFiles = await database.fetchLocalBookFiles(
      instanceId: instanceId, libraryId: libraryId)
    let mappedPaths = Set(existingFiles.map(\.relativePath))

    let directoryContents =
      (try? fileManager.contentsOfDirectory(
        at: root,
        includingPropertiesForKeys: [.isRegularFileKey, .fileSizeKey, .contentModificationDateKey],
        options: [.skipsHiddenFiles]
      )) ?? []
    let diskFiles = directoryContents.filter { url in
      let ext = url.pathExtension.lowercased()
      guard supportedExtensions.contains(ext) else { return false }
      let values = try? url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])
      return values?.isRegularFile == true && (values?.fileSize ?? 0) > 0
    }
    let diskPaths = Set(diskFiles.map(\.lastPathComponent))

    var removedBookIds: [String] = []
    for mapping in existingFiles where !diskPaths.contains(mapping.relativePath) {
      _ = try await database.deleteLocalBook(instanceId: instanceId, bookId: mapping.bookId)
      removedBookIds.append(mapping.bookId)
    }

    var adoptedBooks: [Book] = []
    for fileURL in diskFiles where !mappedPaths.contains(fileURL.lastPathComponent) {
      do {
        if let book = try await adoptUnmappedFile(fileURL, database: database) {
          adoptedBooks.append(book)
        }
      } catch {
        logger.error(
          "❌ Failed to adopt local file \(fileURL.lastPathComponent): \(error.diagnosticDescription)"
        )
      }
    }

    let changedBookIds = removedBookIds + adoptedBooks.map(\.id)
    guard !changedBookIds.isEmpty else { return }
    await ContentProjectionNotifier.postBooksAndSeriesDidChange(
      bookIds: changedBookIds,
      instanceId: instanceId,
      reason: .content
    )
    await SyncService.postSidebarProjectionDidChange(instanceId: instanceId)
    await DashboardSectionRefreshNotifier.postAll(
      source: .auto, reason: "Local library reconciled")
  }

  private static func adoptUnmappedFile(
    _ fileURL: URL,
    database: DatabaseOperator
  ) async throws -> Book? {
    let (partialHash, fullHash) = try await LocalBookImportWorker.hashes(for: fileURL)
    if await database.fetchLocalBookFileByFullHash(instanceId: LocalInstance.instanceId, fullHash: fullHash) != nil {
      return nil
    }

    let attributes = try? FileManager.default.attributesOfItem(atPath: fileURL.path)
    let fileSize = (attributes?[.size] as? NSNumber)?.int64Value ?? 0
    let fileMtime = attributes?[.modificationDate] as? Date
    let bookId = UUID().uuidString
    let metadata = try await LocalMetadataExtractor.extract(
      from: fileURL,
      fallbackTitle: fileURL.lastPathComponent
    )

    return try await LocalCatalogWriter.upsertOneshot(
      bookId: bookId,
      fileName: fileURL.lastPathComponent,
      fileSize: fileSize,
      fileMtime: fileMtime,
      relativePath: fileURL.lastPathComponent,
      partialHash: partialHash,
      fullHash: fullHash,
      metadata: metadata
    )
  }
}
