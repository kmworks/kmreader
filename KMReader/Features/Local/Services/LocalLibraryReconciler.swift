//
// LocalLibraryReconciler.swift
//
//

import Foundation

/// Coalesces reconciliation of `Documents/LocalLibrary/` with GRDB so instance
/// activation and imports never catalog, rename, or prune the same file twice.
actor LocalLibraryReconciler {
  static let shared = LocalLibraryReconciler()

  private static let supportedExtensions: Set<String> = ["cbz", "cbr", "zip", "rar", "pdf"]

  private let logger = AppLogger(.offline)
  private var inFlightTask: Task<Void, Never>?
  private var lastCompletedInstanceId: String?
  private var attemptedFingerprints = Set<String>()

  private init() {}

  /// Joins an in-flight reconcile if one is running; otherwise starts one.
  func reconcileIfNeeded(force: Bool = false) async {
    if let inFlightTask {
      await inFlightTask.value
      return
    }
    let instanceId = LocalInstance.instanceId
    if !force, lastCompletedInstanceId == instanceId {
      return
    }

    let task = Task { [weak self] in
      guard let self else { return }
      await self.performReconcile(instanceId: instanceId)
    }
    inFlightTask = task
    await task.value
    inFlightTask = nil
  }

  private func performReconcile(instanceId: String) async {
    let libraryId = LocalInstance.defaultLibraryId
    let root = BookStorageLayout.localLibraryDirectoryURL()
    let fileManager = FileManager.default

    var isDirectory: ObjCBool = false
    guard fileManager.fileExists(atPath: root.path, isDirectory: &isDirectory), isDirectory.boolValue else {
      lastCompletedInstanceId = instanceId
      return
    }

    // An unreadable directory (e.g. before first device unlock) is never an
    // empty library: abort without pruning any catalog rows.
    let directoryContents: [URL]
    do {
      directoryContents = try fileManager.contentsOfDirectory(
        at: root,
        includingPropertiesForKeys: [.isRegularFileKey, .fileSizeKey, .contentModificationDateKey],
        options: [.skipsHiddenFiles]
      )
    } catch {
      logger.error("⏭️ Skipping local reconcile; directory unreadable: \(error.diagnosticDescription)")
      return
    }

    let database: DatabaseOperator
    let existingFiles: [LocalBookFile]
    do {
      database = try await DatabaseOperator.database()
      existingFiles = try await database.fetchLocalBookFiles(
        instanceId: instanceId, libraryId: libraryId)
    } catch {
      logger.error("⏭️ Skipping local reconcile; mappings unreadable: \(error.diagnosticDescription)")
      return
    }

    let diskFiles = directoryContents.filter { url in
      guard Self.supportedExtensions.contains(url.pathExtension.lowercased()) else { return false }
      let values = try? url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])
      return values?.isRegularFile == true && (values?.fileSize ?? 0) > 0
    }
    let mappedPaths = Set(existingFiles.map(\.relativePath))
    let diskPaths = Set(diskFiles.map(\.lastPathComponent))
    var missingMappings = existingFiles.filter { !diskPaths.contains($0.relativePath) }
    let unmappedDiskFiles = diskFiles.filter { !mappedPaths.contains($0.lastPathComponent) }

    var changedBookIds: [String] = []

    for fileURL in unmappedDiskFiles {
      if Task.isCancelled { return }
      let attributes = try? fileManager.attributesOfItem(atPath: fileURL.path)
      let fileSize = (attributes?[.size] as? NSNumber)?.int64Value ?? 0
      let fileMtime = attributes?[.modificationDate] as? Date
      let fingerprint = "\(fileURL.lastPathComponent):\(fileSize):\(fileMtime?.timeIntervalSince1970 ?? 0)"
      guard !attemptedFingerprints.contains(fingerprint) else { continue }
      attemptedFingerprints.insert(fingerprint)

      do {
        let (partialHash, fullHash) = try await LocalBookImportWorker.hashes(for: fileURL)

        // A rename in Files.app keeps the book's identity, progress, and bookmarks.
        if let index = missingMappings.firstIndex(where: { $0.fullHash == fullHash }) {
          let mapping = missingMappings.remove(at: index)
          try await database.updateLocalBookFilePath(
            instanceId: instanceId,
            bookId: mapping.bookId,
            newRelativePath: fileURL.lastPathComponent,
            fileMtime: fileMtime
          )
          changedBookIds.append(mapping.bookId)
          logger.info("♻️ Re-linked renamed local book \(mapping.bookId) → \(fileURL.lastPathComponent)")
          continue
        }

        guard
          await database.fetchLocalBookFileByFullHash(
            instanceId: instanceId, fullHash: fullHash) == nil
        else { continue }

        let stem = (fileURL.lastPathComponent as NSString).deletingPathExtension
        let bookId = UUID(uuidString: stem)?.uuidString ?? UUID().uuidString
        let metadata = try await LocalMetadataExtractor.extract(
          from: fileURL,
          fallbackTitle: stem
        )
        let book = try await LocalCatalogWriter.upsertOneshot(
          bookId: bookId,
          fileName: fileURL.lastPathComponent,
          fileSize: fileSize,
          fileMtime: fileMtime,
          relativePath: fileURL.lastPathComponent,
          partialHash: partialHash,
          fullHash: fullHash,
          metadata: metadata
        )
        changedBookIds.append(book.id)
        logger.info("📚 Adopted unmapped local book: \(fileURL.lastPathComponent)")
      } catch {
        logger.error(
          "❌ Failed to adopt local file \(fileURL.lastPathComponent): \(error.diagnosticDescription)")
      }
    }

    for mapping in missingMappings {
      if Task.isCancelled { return }
      do {
        guard try await database.deleteLocalBook(instanceId: instanceId, bookId: mapping.bookId) != nil else {
          continue
        }
        let derivedDirectory = BookStorageLayout.bookDirectoryURL(
          instanceId: instanceId, bookId: mapping.bookId)
        try? fileManager.removeItem(at: derivedDirectory)
        await CacheManager.clearCache(forBookId: mapping.bookId)
        changedBookIds.append(mapping.bookId)
        logger.info("🧹 Pruned missing local book: \(mapping.relativePath)")
      } catch {
        logger.error(
          "❌ Failed to prune missing local book \(mapping.bookId): \(error.diagnosticDescription)")
      }
    }

    guard !changedBookIds.isEmpty else {
      lastCompletedInstanceId = instanceId
      return
    }
    await ContentProjectionNotifier.postBooksAndSeriesDidChange(
      bookIds: changedBookIds,
      instanceId: instanceId,
      reason: .content
    )
    await SyncService.postSidebarProjectionDidChange(instanceId: instanceId)
    await DashboardSectionRefreshNotifier.postAll(
      source: .auto, reason: "Local library reconciled")
    lastCompletedInstanceId = instanceId
  }
}
