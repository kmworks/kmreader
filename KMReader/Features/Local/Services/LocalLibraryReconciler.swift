//
// LocalLibraryReconciler.swift
//
//

import Foundation

/// Sole owner of `Documents/LocalLibrary/` commits and `local_book_files`
/// reconciliation. Activation, foregrounding, and imports serialize through
/// this actor so a file and its GRDB mapping are never observed half-written.
actor LocalLibraryReconciler {
  static let shared = LocalLibraryReconciler()

  private static let supportedExtensions: Set<String> = ["cbz", "cbr", "zip", "rar", "pdf", "epub"]

  let logger = AppLogger(.offline)
  var attemptedFingerprints = Set<String>()
  var unparseableFingerprints = Set<String>()
  private var inFlightTask: Task<Void, Never>?
  private var scanGeneration = 0
  private var hasCompletedInitialScan = false
  private var lastFullScanGeneration = 0
  private var libraryScanGenerations: [String: Int] = [:]

  private init() {}

  /// Joins an in-flight reconcile if one is running. A `force` caller that
  /// joined a run started before its request schedules (or joins) one fresh
  /// follow-up scan and waits for it to finish.
  @discardableResult
  func reconcileIfNeeded(force: Bool = false) async -> Bool {
    let requestedGeneration = scanGeneration
    while true {
      if let task = inFlightTask {
        await task.value
        // Only clear the handle if no newer run has replaced it meanwhile.
        if inFlightTask == task {
          inFlightTask = nil
        }
        // If the joined scan bailed out early (`hasCompletedInitialScan` still
        // false), non-forced waiters intentionally retry once rather than
        // leaving the library unreconciled until the next foreground.
        continue
      }
      if !force, hasCompletedInitialScan {
        return false
      }
      if force, lastFullScanGeneration > requestedGeneration {
        return true
      }

      scanGeneration += 1
      let myGeneration = scanGeneration
      var didComplete = false
      let task = Task {
        didComplete = await performReconcile()
        if didComplete {
          lastFullScanGeneration = myGeneration
        }
      }
      inFlightTask = task
      await task.value
      if inFlightTask == task {
        inFlightTask = nil
      }
      return didComplete
    }
  }

  /// Atomically moves a staged import into `LocalLibrary/` and writes its GRDB
  /// rows inside the same `DatabaseOperator` transaction.
  func commitImport(_ prepared: LocalBookImportWorker.PreparedImport) async throws -> Book? {
    _ = try await LocalInstanceService.ensureLocalInstance()
    let database = try await DatabaseOperator.database()
    let instanceId = LocalInstance.instanceId
    let libraryId = LocalInstance.defaultLibraryId
    let root = BookStorageLayout.localLibraryDirectoryURL()

    if let existing = await database.fetchLocalBookFileByFullHash(
      instanceId: instanceId, fullHash: prepared.fullHash),
      FileManager.default.fileExists(atPath: root.appendingPathComponent(existing.relativePath).path)
    {
      try? FileManager.default.removeItem(at: prepared.stagingURL)
      return nil
    }

    let existingPaths = Set(
      try await database.fetchLocalBookFiles(
        instanceId: instanceId, libraryId: libraryId
      )
      .map(\.relativePath)
    )
    let destination = LocalBookImportWorker.availableDestinationURL(
      in: root,
      originalFileName: prepared.sourceFileName,
      fallbackStem: prepared.bookId,
      ext: prepared.stagingURL.pathExtension,
      reservedPaths: existingPaths
    )

    do {
      return try await LocalCatalogWriter.upsertBook(
        bookId: prepared.bookId,
        fileName: prepared.sourceFileName,
        fileSize: prepared.fileSize,
        fileMtime: prepared.fileMtime,
        relativePath: destination.lastPathComponent,
        partialHash: prepared.partialHash,
        fullHash: prepared.fullHash,
        metadata: prepared.metadata,
        metadataSeriesTitle: prepared.metadata.seriesGroupingTitle,
        stagingURL: prepared.stagingURL,
        destination: destination
      )
    } catch {
      try? FileManager.default.removeItem(at: prepared.stagingURL)
      throw error
    }
  }

  /// Rescans a single library after any in-flight scan finishes, unless a
  /// newer completed scan already covered this library.
  @discardableResult
  func rescanLibrary(libraryId: String) async -> Bool {
    let isFullScan = libraryId == LocalInstance.defaultLibraryId
    let requestedGeneration = scanGeneration
    while true {
      if let task = inFlightTask {
        await task.value
        if inFlightTask == task {
          inFlightTask = nil
        }
        continue
      }
      let coveredGeneration =
        isFullScan
        ? lastFullScanGeneration
        : max(lastFullScanGeneration, libraryScanGenerations[libraryId] ?? 0)
      if coveredGeneration > requestedGeneration {
        return true
      }

      scanGeneration += 1
      let myGeneration = scanGeneration
      var didComplete = false
      let task = Task {
        if isFullScan {
          didComplete = await performReconcile()
          if didComplete {
            lastFullScanGeneration = myGeneration
          }
        } else if let database = try? await DatabaseOperator.database() {
          didComplete = await reconcileLinkedLibraries(database: database, onlyLibraryId: libraryId)
          if didComplete {
            libraryScanGenerations[libraryId] = myGeneration
          }
        }
      }
      inFlightTask = task
      await task.value
      if inFlightTask == task {
        inFlightTask = nil
      }
      return didComplete
    }
  }

  /// Removes a linked library while owning `inFlightTask` so no new scan can
  /// start mid-removal and retain the released folder scope. User files on
  /// disk are never touched.
  func removeLinkedLibrary(libraryId: String) async throws {
    guard libraryId != LocalInstance.defaultLibraryId else { return }
    while let task = inFlightTask {
      await task.value
      if inFlightTask == task {
        inFlightTask = nil
      }
    }

    scanGeneration += 1
    var removalError: Error?
    let removalTask = Task {
      removalError = await performRemoveLinkedLibrary(libraryId: libraryId)
    }
    inFlightTask = removalTask
    await removalTask.value
    if inFlightTask == removalTask {
      inFlightTask = nil
    }
    if let removalError {
      throw removalError
    }
  }

  private func performRemoveLinkedLibrary(libraryId: String) async -> Error? {
    let instanceId = LocalInstance.instanceId
    let database: DatabaseOperator
    do {
      database = try await DatabaseOperator.database()
    } catch {
      return error
    }
    let storedSource = (try? await database.fetchLocalSources(instanceId: instanceId))?
      .first(where: { $0.libraryId == libraryId })
    let rootURL = storedSource?.bookmarkData.flatMap {
      try? LocalFolderBookmarkService.resolveBookmark($0).url
    }

    let removedFiles: [LocalBookFile]
    do {
      removedFiles = try await database.deleteLocalLibrary(
        instanceId: instanceId, libraryId: libraryId)
    } catch {
      return error
    }
    await LocalFolderAccessManager.shared.release(libraryId: libraryId)

    let fileManager = FileManager.default
    for file in removedFiles {
      let derivedDirectory = BookStorageLayout.bookDirectoryURL(
        instanceId: instanceId, bookId: file.bookId)
      try? fileManager.removeItem(at: derivedDirectory)
      if let rootURL {
        let prefix = "\(libraryId)/"
        let pathInFolder =
          file.relativePath.hasPrefix(prefix)
          ? String(file.relativePath.dropFirst(prefix.count))
          : file.relativePath
        await LocalCoverLoader.evictCachedDocument(
          path: rootURL.appendingPathComponent(pathInFolder).path)
      }
      await CacheManager.clearCache(forBookId: file.bookId)
    }

    libraryScanGenerations.removeValue(forKey: libraryId)
    if !removedFiles.isEmpty {
      await ContentProjectionNotifier.postBooksAndSeriesDidChange(
        bookIds: removedFiles.map(\.bookId),
        instanceId: instanceId,
        reason: .content
      )
    }
    await SyncService.postSidebarProjectionDidChange(instanceId: instanceId)
    await DashboardSectionRefreshNotifier.postAll(
      source: .manual, reason: "Linked library removed")
    return nil
  }

  private func performReconcile() async -> Bool {
    do {
      _ = try await LocalInstanceService.ensureLocalInstance()
    } catch {
      logger.error("⏭️ Skipping local reconcile; instance unavailable: \(error.diagnosticDescription)")
      return false
    }

    let instanceId = LocalInstance.instanceId
    let libraryId = LocalInstance.defaultLibraryId
    let root = BookStorageLayout.localLibraryDirectoryURL()
    let fileManager = FileManager.default

    // Read mappings before listing the directory so a file committed in between
    // is present in `diskPaths` rather than mistaken for a missing original.
    let database: DatabaseOperator
    let existingFiles: [LocalBookFile]
    do {
      database = try await DatabaseOperator.database()
      existingFiles = try await database.fetchLocalBookFiles(
        instanceId: instanceId, libraryId: libraryId)
    } catch {
      logger.error("⏭️ Skipping local reconcile; mappings unreadable: \(error.diagnosticDescription)")
      return false
    }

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
          options: []
        )
      } catch {
        logger.error("⏭️ Skipping local reconcile; directory unreadable: \(error.diagnosticDescription)")
        return false
      }
    } else {
      // The user deleted the whole LocalLibrary folder in Files: prune stale rows.
      directoryContents = []
    }

    // Clean up staging files orphaned by a previous process's interruption.
    // Current-process staging files carry `sessionToken` and are never touched.
    let currentStagingPrefix = ".\(LocalBookImportWorker.sessionToken)-"
    for url in directoryContents
    where url.lastPathComponent.hasSuffix("-staging.\(url.pathExtension)")
      && url.lastPathComponent.hasPrefix(".")
      && !url.lastPathComponent.hasPrefix(currentStagingPrefix)
    {
      try? fileManager.removeItem(at: url)
    }

    let diskFiles = directoryContents.filter { url in
      guard !url.lastPathComponent.hasPrefix("."),
        Self.supportedExtensions.contains(url.pathExtension.lowercased())
      else { return false }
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
      guard !attemptedFingerprints.contains(fingerprint),
        !unparseableFingerprints.contains(fingerprint)
      else { continue }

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
          try await database.updateLocalBookLocation(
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
        let metadata: ExtractedLocalBookMetadata
        do {
          metadata = try await LocalMetadataExtractor.extract(
            from: fileURL,
            fallbackTitle: stem
          )
        } catch {
          attemptedFingerprints.insert(fingerprint)
          unparseableFingerprints.insert(fingerprint)
          logger.warning(
            "⏭️ Skipping unreadable local file \(fileURL.lastPathComponent): \(error.diagnosticDescription)")
          continue
        }
        let book = try await LocalCatalogWriter.upsertBook(
          bookId: bookId,
          fileName: fileURL.lastPathComponent,
          fileSize: fileSize,
          fileMtime: fileMtime,
          relativePath: fileURL.lastPathComponent,
          partialHash: partialHash,
          fullHash: fullHash,
          metadata: metadata,
          metadataSeriesTitle: metadata.seriesGroupingTitle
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
        let originalURL = root.appendingPathComponent(mapping.relativePath)
        guard !fileManager.fileExists(atPath: originalURL.path) else { continue }
        do {
          guard
            try await database.deleteLocalBook(
              instanceId: instanceId,
              bookId: mapping.bookId,
              expectedRelativePath: mapping.relativePath
            ) != nil
          else {
            continue
          }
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

    if AppConfig.current.isLocal {
      await reconcileLinkedLibraries(database: database)
    }
    await backfillMetadataSeriesIfNeeded(database: database, instanceId: instanceId)
    try? await database.deleteEmptyMetadataSeriesMappings(instanceId: instanceId)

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
    return true
  }

  /// Existing installs may already have ungrouped standalone EPUBs (managed
  /// or linked-folder root files) from before metadata series grouping.
  /// Tracks completion per library so an unavailable linked folder never
  /// forces re-parsing the managed library on every reconcile.
  private func backfillMetadataSeriesIfNeeded(database: DatabaseOperator, instanceId: String) async {
    guard AppConfig.current.isLocal else { return }
    var completed = Set(AppConfig.localMetadataSeriesBackfilledLibraryIds)
    let initialCompleted = completed
    var changed: [String] = []

    if !completed.contains(LocalInstance.defaultLibraryId) {
      do {
        let files = try await database.fetchLocalBookFiles(
          instanceId: instanceId, libraryId: LocalInstance.defaultLibraryId)
        let root = BookStorageLayout.localLibraryDirectoryURL()
        for file in files where file.relativePath.lowercased().hasSuffix(".epub") {
          guard await database.fetchBookSeriesId(instanceId: instanceId, bookId: file.bookId) == file.bookId
          else { continue }
          let url = root.appendingPathComponent(file.relativePath)
          if try await regroupStandaloneEpub(database: database, instanceId: instanceId, bookId: file.bookId, url: url)
          {
            changed.append(file.bookId)
          }
        }
        completed.insert(LocalInstance.defaultLibraryId)
      } catch {
        logger.warning("⏭️ Managed metadata-series backfill deferred: \(error.diagnosticDescription)")
      }
    }

    do {
      let sources = try await database.fetchLocalSources(instanceId: instanceId)
      let validIds = Set(sources.map(\.libraryId) + [LocalInstance.defaultLibraryId])
      if !completed.isSubset(of: validIds) {
        completed.formIntersection(validIds)
        AppConfig.localMetadataSeriesBackfilledLibraryIds =
          AppConfig.localMetadataSeriesBackfilledLibraryIds.filter { validIds.contains($0) }
      }
      for source in sources where source.kind == .folder && !completed.contains(source.libraryId) {
        do {
          let rootURL = try await LocalFolderAccessManager.shared.retainedRootURL(for: source)
          let files = try await database.fetchLocalBookFiles(
            instanceId: instanceId, libraryId: source.libraryId)
          let prefix = "\(source.libraryId)/"
          for file in files {
            let pathInFolder =
              file.relativePath.hasPrefix(prefix)
              ? String(file.relativePath.dropFirst(prefix.count))
              : file.relativePath
            guard !pathInFolder.contains("/"),
              pathInFolder.lowercased().hasSuffix(".epub"),
              await database.fetchBookSeriesId(instanceId: instanceId, bookId: file.bookId) == file.bookId
            else { continue }
            let url = rootURL.appendingPathComponent(pathInFolder)
            if try await regroupStandaloneEpub(
              database: database, instanceId: instanceId, bookId: file.bookId, url: url)
            {
              changed.append(file.bookId)
            }
          }
          completed.insert(source.libraryId)
        } catch {
          logger.warning(
            "⏭️ Linked metadata-series backfill deferred for \(source.libraryId): \(error.diagnosticDescription)")
        }
      }
    } catch {
      logger.warning("⏭️ Linked sources unavailable for backfill: \(error.diagnosticDescription)")
    }

    if !changed.isEmpty {
      await ContentProjectionNotifier.postBooksAndSeriesDidChange(
        bookIds: changed,
        instanceId: instanceId,
        reason: .content
      )
    }
    let added = completed.subtracting(initialCompleted)
    if !added.isEmpty {
      var merged = Set(AppConfig.localMetadataSeriesBackfilledLibraryIds)
      merged.formUnion(added)
      AppConfig.localMetadataSeriesBackfilledLibraryIds = merged.sorted()
    }
  }

  /// Parse failures on individual EPUBs are skipped; database write failures
  /// propagate so the library's backfill is retried on a later reconcile.
  private func regroupStandaloneEpub(
    database: DatabaseOperator,
    instanceId: String,
    bookId: String,
    url: URL
  ) async throws -> Bool {
    let metadata: ExtractedLocalBookMetadata
    do {
      metadata = try await LocalMetadataExtractor.extract(
        from: url, fallbackTitle: url.deletingPathExtension().lastPathComponent)
    } catch {
      logger.warning("⏭️ Skipping backfill for \(url.lastPathComponent): \(error.diagnosticDescription)")
      return false
    }
    guard metadata.seriesGroupingTitle != nil else { return false }
    return try await database.regroupBookIntoMetadataSeries(
      instanceId: instanceId, bookId: bookId, metadata: metadata)
  }
}
