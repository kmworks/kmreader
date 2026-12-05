//
// LocalLibraryReconciler.swift
//
//

import Foundation

/// Coalesces reconciliation of `Documents/LocalLibrary/` with GRDB so instance
/// activation, foregrounding, and imports never catalog, rename, or prune the
/// same file twice.
actor LocalLibraryReconciler {
  static let shared = LocalLibraryReconciler()

  private static let supportedExtensions: Set<String> = ["cbz", "cbr", "zip", "rar", "pdf"]

  private let logger = AppLogger(.offline)
  private var inFlightTask: Task<Void, Never>?
  private var hasCompletedInitialScan = false
  private var attemptedFingerprints = Set<String>()

  private init() {}

  /// Joins an in-flight reconcile if one is running; otherwise starts one.
  func reconcileIfNeeded(force: Bool = false) async {
    if let inFlightTask {
      await inFlightTask.value
      return
    }
    if !force, hasCompletedInitialScan {
      return
    }
    if force {
      attemptedFingerprints.removeAll()
    }

    let task = Task {
      await performReconcile()
    }
    inFlightTask = task
    await task.value
    inFlightTask = nil
  }

  private func performReconcile() async {
    let instanceId = LocalInstance.instanceId
    let libraryId = LocalInstance.defaultLibraryId
    let root = BookStorageLayout.localLibraryDirectoryURL()
    let fileManager = FileManager.default

    var isDirectory: ObjCBool = false
    let directoryExists = fileManager.fileExists(atPath: root.path, isDirectory: &isDirectory)
    let directoryContents: [URL]
    if directoryExists {
      // An unreadable directory (e.g. before first device unlock) is never an
      // empty library: abort without pruning any catalog rows.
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
    } else {
      // The user deleted the whole LocalLibrary folder in Files: prune stale rows.
      directoryContents = []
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

    // A previously skipped duplicate may now be the renamed original of a
    // missing mapping, so re-evaluate skipped files whenever rows go missing.
    if !missingMappings.isEmpty {
      attemptedFingerprints.removeAll()
    }

    var changedBookIds: [String] = []
    var hadReadFailure = false

    for fileURL in unmappedDiskFiles {
      let attributes = try? fileManager.attributesOfItem(atPath: fileURL.path)
      let fileSize = (attributes?[.size] as? NSNumber)?.int64Value ?? 0
      let fileMtime = attributes?[.modificationDate] as? Date
      let fingerprint = "\(fileURL.lastPathComponent):\(fileSize):\(fileMtime?.timeIntervalSince1970 ?? 0)"
      guard !attemptedFingerprints.contains(fingerprint) else { continue }

      let partialHash: String
      let fullHash: String
      do {
        (partialHash, fullHash) = try await LocalBookImportWorker.hashes(for: fileURL)
      } catch {
        hadReadFailure = true
        logger.error(
          "⏭️ Could not read local file \(fileURL.lastPathComponent): \(error.diagnosticDescription)")
        continue
      }

      do {
        // A rename in Files.app keeps the book's identity, progress, and bookmarks.
        if let index = missingMappings.firstIndex(where: { $0.fullHash == fullHash }) {
          let mapping = missingMappings.remove(at: index)
          try await database.updateLocalBookFilePath(
            instanceId: instanceId,
            bookId: mapping.bookId,
            newRelativePath: fileURL.lastPathComponent,
            fileMtime: fileMtime
          )
          attemptedFingerprints.insert(fingerprint)
          changedBookIds.append(mapping.bookId)
          logger.info("♻️ Re-linked renamed local book \(mapping.bookId) → \(fileURL.lastPathComponent)")
          continue
        }

        if await database.fetchLocalBookFileByFullHash(
          instanceId: instanceId, fullHash: fullHash) != nil
        {
          attemptedFingerprints.insert(fingerprint)
          continue
        }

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
        attemptedFingerprints.insert(fingerprint)
        changedBookIds.append(book.id)
        logger.info("📚 Adopted unmapped local book: \(fileURL.lastPathComponent)")
      } catch {
        logger.error(
          "❌ Failed to adopt local file \(fileURL.lastPathComponent): \(error.diagnosticDescription)")
      }
    }

    if hadReadFailure {
      logger.warning("⏭️ Skipping local prune pass because some files could not be read")
    } else {
      for mapping in missingMappings {
        do {
          guard try await database.deleteLocalBook(instanceId: instanceId, bookId: mapping.bookId) != nil else {
            continue
          }
          let originalURL = root.appendingPathComponent(mapping.relativePath)
          try? fileManager.removeItem(at: originalURL)
          let derivedDirectory = BookStorageLayout.bookDirectoryURL(
            instanceId: instanceId, bookId: mapping.bookId)
          try? fileManager.removeItem(at: derivedDirectory)
          await LocalCoverLoader.evictCachedDocument(path: originalURL.path)
          await CacheManager.clearCache(forBookId: mapping.bookId)
          changedBookIds.append(mapping.bookId)
          logger.info("🧹 Pruned missing local book: \(mapping.relativePath)")
        } catch {
          logger.error(
            "❌ Failed to prune missing local book \(mapping.bookId): \(error.diagnosticDescription)")
        }
      }
    }

    if !changedBookIds.isEmpty {
      await ContentProjectionNotifier.postBooksAndSeriesDidChange(
        bookIds: changedBookIds,
        instanceId: instanceId,
        reason: .content
      )
      await SyncService.postSidebarProjectionDidChange(instanceId: instanceId)
      await DashboardSectionRefreshNotifier.postAll(
        source: .auto, reason: "Local library reconciled")
    }
    hasCompletedInitialScan = true
  }
}
