//
// LocalLibraryReconciler.swift
//
//

import Foundation

/// Sole owner of `Documents/LocalLibrary/` commits, local book deletion, and
/// `local_book_files` reconciliation. Every scan, import commit, and deletion
/// runs through one FIFO `enqueue` queue so a file and its GRDB mapping are
/// never observed half-written or interleaved with another mutation.
actor LocalLibraryReconciler {
  static let shared = LocalLibraryReconciler()

  static let supportedExtensions: Set<String> = ["cbz", "cbr", "zip", "rar", "pdf", "epub"]

  struct ScannedLocalFile {
    let url: URL
    let relativePath: String
    let seriesFolder: String?
    let fileSize: Int64
    let fileMtime: Date?
    let fileInode: Int64?

    var fingerprint: String {
      "\(relativePath):\(fileSize):\(fileMtime?.timeIntervalSince1970 ?? 0):\(fileInode ?? 0)"
    }
  }

  let logger = AppLogger(.offline)
  var attemptedFingerprints = Set<String>()
  var unparseableFingerprints = Set<String>()
  private static let automaticScanInterval: TimeInterval = 30
  private var isExecutingOperation = false
  private var operationWaiters: [CheckedContinuation<Void, Never>] = []
  private var scanGeneration = 0
  private var lastAutomaticScanAt: Date?
  private var hasCompletedInitialScan = false
  private var lastFullScanGeneration = 0
  private var libraryScanGenerations: [String: Int] = [:]

  private init() {}

  /// Serializes every catalog/filesystem mutation in FIFO order using an
  /// actor-isolated continuation queue (no unstructured tasks or closures sent
  /// across isolation boundaries).
  @discardableResult
  func enqueue<T>(_ operation: () async throws -> T) async rethrows -> T {
    await acquireOperationSlot()
    defer { releaseOperationSlot() }
    return try await operation()
  }

  private func acquireOperationSlot() async {
    if !isExecutingOperation {
      isExecutingOperation = true
      return
    }
    await withCheckedContinuation { continuation in
      operationWaiters.append(continuation)
    }
  }

  private func releaseOperationSlot() {
    if operationWaiters.isEmpty {
      isExecutingOperation = false
    } else {
      operationWaiters.removeFirst().resume()
    }
  }

  /// Joins any queued/in-flight operation; a forced scan requested while an
  /// earlier scan is queued is coalesced once that scan completes.
  @discardableResult
  func reconcileIfNeeded(force: Bool = false) async -> Bool {
    let requestedGeneration = scanGeneration
    return await enqueue {
      if !force, self.hasCompletedInitialScan {
        return false
      }
      if force, self.lastFullScanGeneration > requestedGeneration {
        return true
      }
      self.scanGeneration += 1
      let myGeneration = self.scanGeneration
      let didComplete = await self.performReconcile()
      if didComplete {
        self.lastFullScanGeneration = myGeneration
      }
      return didComplete
    }
  }

  /// Throttles automatic foreground reconciles so rapid app-switcher or
  /// sheet-dismissal activations do not re-scan every linked folder within
  /// 30 seconds. Explicit user refreshes and imports bypass this throttle.
  @discardableResult
  func reconcileOnForeground() async -> Bool {
    let now = Date()
    if let lastAutomaticScanAt,
      now.timeIntervalSince(lastAutomaticScanAt) < Self.automaticScanInterval
    {
      return false
    }
    lastAutomaticScanAt = now
    let didComplete = await reconcileIfNeeded(force: true)
    if !didComplete, lastAutomaticScanAt == now {
      lastAutomaticScanAt = nil
    }
    return didComplete
  }

  /// Rescans a single library after queued operations finish, unless an
  /// earlier queued scan already covered this library.
  @discardableResult
  func rescanLibrary(libraryId: String) async -> Bool {
    let isFullScan = libraryId == LocalInstance.defaultLibraryId
    let requestedGeneration = scanGeneration
    return await enqueue {
      let coveredGeneration =
        isFullScan
        ? self.lastFullScanGeneration
        : max(self.lastFullScanGeneration, self.libraryScanGenerations[libraryId] ?? 0)
      if coveredGeneration > requestedGeneration {
        return true
      }
      self.scanGeneration += 1
      let myGeneration = self.scanGeneration
      var didComplete = false
      if isFullScan {
        didComplete = await self.performReconcile()
        if didComplete {
          self.lastFullScanGeneration = myGeneration
        }
      } else if let database = try? await DatabaseOperator.database() {
        let linked = await self.reconcileLinkedLibraries(
          database: database, onlyLibraryId: libraryId)
        didComplete = linked.completed
        if didComplete {
          self.libraryScanGenerations[libraryId] = myGeneration
        }
        await self.postLibraryChanges(
          bookIds: linked.changedBookIds, source: .auto, reason: "Linked library rescanned")
      }
      return didComplete
    }
  }

  /// Atomically moves a staged import into `LocalLibrary/` and writes its GRDB
  /// rows inside the same `DatabaseOperator` transaction. `reservedPaths`
  /// caches the library's taken filenames across a multi-file import batch.
  func commitImport(
    _ prepared: LocalBookImportWorker.PreparedImport,
    reservedPaths: inout Set<String>?
  ) async throws -> Book? {
    try await enqueue {
      let instanceId = LocalInstance.instanceId
      let libraryId = LocalInstance.defaultLibraryId
      let root = BookStorageLayout.localLibraryDirectoryURL()
      let database: DatabaseOperator
      do {
        _ = try await LocalInstanceService.ensureLocalInstance()
        database = try await DatabaseOperator.database()
      } catch {
        try? FileManager.default.removeItem(at: prepared.stagingURL)
        throw error
      }

      do {
        if let existing = await database.fetchLocalBookFileByFullHash(
          instanceId: instanceId,
          libraryId: libraryId,
          fullHash: prepared.fullHash),
          FileManager.default.fileExists(atPath: root.appendingPathComponent(existing.relativePath).path)
        {
          try? FileManager.default.removeItem(at: prepared.stagingURL)
          return nil
        }

        // availableDestinationURL also checks the filesystem, so a batch-cached
        // set stays safe even if another queued operation changes rows mid-batch.
        if reservedPaths == nil {
          reservedPaths = try await database.fetchLocalBookFilePaths(
            instanceId: instanceId, libraryId: libraryId)
        }
        let destination = LocalBookImportWorker.availableDestinationURL(
          in: root,
          originalFileName: prepared.sourceFileName,
          fallbackStem: prepared.bookId,
          ext: prepared.stagingURL.pathExtension,
          reservedPaths: reservedPaths ?? []
        )

        let book = try await LocalCatalogWriter.upsertBook(
          bookId: prepared.bookId,
          fileName: prepared.sourceFileName,
          fileSize: prepared.fileSize,
          fileMtime: prepared.fileMtime,
          relativePath: destination.lastPathComponent,
          partialHash: prepared.partialHash,
          fullHash: prepared.fullHash,
          metadata: prepared.metadata,
          metadataSeriesTitle: prepared.metadata.seriesGroupingTitle,
          fileInode: BookStorageLayout.fileInode(for: prepared.stagingURL),
          stagingURL: prepared.stagingURL,
          destination: destination
        )
        reservedPaths?.insert(destination.lastPathComponent)
        return book
      } catch {
        try? FileManager.default.removeItem(at: prepared.stagingURL)
        throw error
      }
    }
  }

  /// Deletes a managed book's original file before removing its catalog rows,
  /// serialized with scans and imports. A crash between the two steps leaves a
  /// dangling row that the next reconcile safely prunes (never a resurrection).
  func deleteBook(bookId: String) async throws {
    try await enqueue {
      let instanceId = LocalInstance.instanceId
      let database = try await DatabaseOperator.database()
      guard let mapping = await database.fetchLocalBookFile(instanceId: instanceId, bookId: bookId)
      else { return }
      guard mapping.libraryId == LocalInstance.defaultLibraryId else {
        throw AppErrorType.operationFailed(
          message: String(localized: "Books in a linked folder cannot be deleted from KMReader."))
      }

      let originalURL = BookStorageLayout.localLibraryDirectoryURL()
        .appendingPathComponent(mapping.relativePath)
      if FileManager.default.fileExists(atPath: originalURL.path) {
        try FileManager.default.removeItem(at: originalURL)
      }
      guard
        try await database.deleteLocalBook(
          instanceId: instanceId, bookId: bookId, expectedRelativePath: mapping.relativePath) != nil
      else { return }

      await LocalCoverLoader.evictCachedDocument(path: originalURL.path)
      let derivedDirectory = BookStorageLayout.bookDirectoryURL(
        instanceId: instanceId, bookId: bookId)
      try? FileManager.default.removeItem(at: derivedDirectory)
      await CacheManager.clearCache(forBookId: bookId)

      await ContentProjectionNotifier.postBooksAndSeriesDidChange(
        bookIds: [bookId],
        instanceId: instanceId,
        reason: .content
      )
      await SyncService.postSidebarProjectionDidChange(instanceId: instanceId)
      await DashboardSectionRefreshNotifier.postAll(
        source: .manual, reason: "Local book deleted")
    }
  }

  /// Removes a linked library without touching user files on disk.
  func removeLinkedLibrary(libraryId: String) async throws {
    guard libraryId != LocalInstance.defaultLibraryId else { return }
    try await enqueue {
      self.scanGeneration += 1
      if let error = await self.performRemoveLinkedLibrary(libraryId: libraryId) {
        throw error
      }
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
        let pathInFolder = LocalBookLocation.pathInFolder(
          relativePath: file.relativePath, libraryId: libraryId)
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
    let database: DatabaseOperator
    do {
      database = try await DatabaseOperator.database()
    } catch {
      logger.error("⏭️ Skipping local reconcile; database unavailable: \(error.diagnosticDescription)")
      return false
    }

    var isDirectory: ObjCBool = false
    let directoryExists = fileManager.fileExists(atPath: root.path, isDirectory: &isDirectory)
    let directoryContents: [URL]
    if directoryExists {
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
      directoryContents = []
    }

    // Clean up staging files orphaned by a previous process's interruption.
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
    let scanned = diskFiles.map { url in
      let values = try? url.resourceValues(forKeys: [
        .fileSizeKey, .contentModificationDateKey,
      ])
      return ScannedLocalFile(
        url: url,
        relativePath: url.lastPathComponent,
        seriesFolder: nil,
        fileSize: Int64(values?.fileSize ?? 0),
        fileMtime: values?.contentModificationDate,
        fileInode: BookStorageLayout.fileInode(for: url)
      )
    }

    let result = await reconcileLibraryFiles(
      libraryId: libraryId,
      scannedFiles: scanned,
      canPrune: true,
      originalURL: { root.appendingPathComponent($0) },
      originalExists: { fileManager.fileExists(atPath: $0.path) },
      resolveFolderSeries: { _, _, _ in nil },
      database: database
    )

    var allChangedBookIds = result.changed
    if AppConfig.current.isLocal {
      let linked = await reconcileLinkedLibraries(database: database)
      allChangedBookIds.append(contentsOf: linked.changedBookIds)
    }
    await backfillEpubDivinaAnalysisIfNeeded(database: database, instanceId: instanceId)
    await backfillMetadataSeriesIfNeeded(database: database, instanceId: instanceId)
    try? await database.deleteEmptyMetadataSeriesMappings(instanceId: instanceId)

    await postLibraryChanges(
      bookIds: allChangedBookIds, source: .auto, reason: "Local library reconciled")
    hasCompletedInitialScan = true
    if result.completed {
      lastAutomaticScanAt = Date()
    }
    return result.completed
  }

  func postLibraryChanges(bookIds: [String], source: DashboardRefreshSource, reason: String) async {
    guard !bookIds.isEmpty else { return }
    let instanceId = LocalInstance.instanceId
    await ContentProjectionNotifier.postBooksAndSeriesDidChange(
      bookIds: bookIds,
      instanceId: instanceId,
      reason: .content
    )
    await SyncService.postSidebarProjectionDidChange(instanceId: instanceId)
    await DashboardSectionRefreshNotifier.postAll(source: source, reason: reason)
  }

  /// Shared reconcile pipeline for managed and linked libraries:
  /// hash-check modified files for moves first, refresh genuine in-place edits,
  /// re-link or adopt unmapped files, then prune confirmed-missing mappings.
  func reconcileLibraryFiles(
    libraryId: String,
    scannedFiles: [ScannedLocalFile],
    canPrune: Bool,
    originalURL: (String) -> URL,
    originalExists: (URL) -> Bool,
    resolveFolderSeries: (
      _ folder: String,
      _ missingMappings: [LocalBookFile],
      _ scannedPaths: Set<String>
    ) async throws -> String?,
    database: DatabaseOperator
  ) async -> (changed: [String], completed: Bool) {
    let instanceId = LocalInstance.instanceId
    let existingFiles: [LocalBookFile]
    do {
      existingFiles = try await database.fetchLocalBookFiles(
        instanceId: instanceId, libraryId: libraryId)
    } catch {
      logger.error("⏭️ Local mappings unreadable for \(libraryId): \(error.diagnosticDescription)")
      return ([], false)
    }

    let scannedPaths = Set(scannedFiles.map(\.relativePath))
    let mappedPaths = Set(existingFiles.map(\.relativePath))
    let scannedByPath = Dictionary(
      scannedFiles.map { ($0.relativePath, $0) },
      uniquingKeysWith: { first, _ in first }
    )

    var missingMappings = existingFiles.filter { !scannedPaths.contains($0.relativePath) }
    var filesToMatch = scannedFiles.filter { !mappedPaths.contains($0.relativePath) }
    if !missingMappings.isEmpty {
      attemptedFingerprints.removeAll()
    }

    var changedBookIds: [String] = []
    var hadReadFailure = !canPrune
    var precomputedHashes: [String: (partial: String, full: String)] = [:]

    // Pass 1a: hash every mapped file whose size, mtime, or inode changed.
    // Same-volume `mv` preserves mtime and can keep size identical, so an
    // inode change is the only cheap signal for swaps and overwrite-moves.
    // Metadata-only updates (including first-scan inode adoption and NAS
    // remounts where size and mtime still match) are flushed in one write.
    var inodeToBookId: [Int64: String] = [:]
    for file in existingFiles {
      if let inode = file.fileInode { inodeToBookId[inode] = file.bookId }
    }
    var pendingMtimeUpdates: [(bookId: String, fileSize: Int64, fileMtime: Date?, fileInode: Int64?)] = []
    var modifiedCandidates: [(existing: LocalBookFile, scanned: ScannedLocalFile, fullHash: String)] = []
    for existing in existingFiles {
      guard let scanned = scannedByPath[existing.relativePath] else { continue }
      let sizeOrMtimeChanged =
        existing.fileSize != scanned.fileSize
        || !LocalBookImportWorker.mtimesMatch(existing.fileMtime, scanned.fileMtime)
      if !sizeOrMtimeChanged, let scannedInode = scanned.fileInode {
        if existing.fileInode == nil || inodeToBookId[scannedInode] == nil {
          if existing.fileInode != scannedInode || existing.fileSize != scanned.fileSize {
            pendingMtimeUpdates.append(
              (existing.bookId, scanned.fileSize, scanned.fileMtime, scannedInode))
          }
          continue
        }
      }
      guard
        sizeOrMtimeChanged
          || scanned.fileInode != nil && existing.fileInode != nil && scanned.fileInode != existing.fileInode
      else { continue }
      guard !unparseableFingerprints.contains(scanned.fingerprint) else { continue }

      do {
        let hashes = try await LocalBookImportWorker.hashes(for: scanned.url)
        precomputedHashes[scanned.relativePath] = hashes
        if existing.fullHash != hashes.full {
          modifiedCandidates.append((existing, scanned, hashes.full))
        } else {
          // Only mtime/inode changed; record it without re-extracting or clearing caches.
          pendingMtimeUpdates.append(
            (existing.bookId, scanned.fileSize, scanned.fileMtime, scanned.fileInode))
        }
      } catch {
        hadReadFailure = true
        logger.error(
          "❌ Failed to read modified local book \(scanned.relativePath): \(error.diagnosticDescription)")
      }
    }
    await database.updateLocalBookFileMtimes(pendingMtimeUpdates)

    // Pass 1b: classify content moves before any in-place refresh. A changed
    // path whose new bytes match a missing mapping (sequential rename) or
    // another changed book (swap/rotation) is a move candidate, and its former
    // book joins missingMappings so Pass 2 can match it at its new path.
    let oldHashToBookId = Dictionary(
      existingFiles.map { ($0.fullHash, $0.bookId) },
      uniquingKeysWith: { first, _ in first }
    )
    let changedExistingIds = Set(modifiedCandidates.map(\.existing.bookId))
    var moveCandidatePaths = Set<String>()
    var displacedBookIds = Set<String>()
    for candidate in modifiedCandidates {
      let matchesMissing = missingMappings.contains { $0.fullHash == candidate.fullHash }
      let siblingMatch: LocalBookFile? = {
        guard let siblingId = oldHashToBookId[candidate.fullHash],
          siblingId != candidate.existing.bookId,
          changedExistingIds.contains(siblingId)
        else { return nil }
        return existingFiles.first { $0.bookId == siblingId }
      }()
      if matchesMissing || siblingMatch != nil {
        moveCandidatePaths.insert(candidate.scanned.relativePath)
        if !filesToMatch.contains(where: { $0.relativePath == candidate.scanned.relativePath }) {
          filesToMatch.append(candidate.scanned)
        }
        displacedBookIds.insert(candidate.existing.bookId)
        if let siblingMatch {
          // The sibling's former path is vacated by this move, so its new
          // bytes must go through Pass 2 rather than an in-place refresh or
          // an early adoption that would collide on UNIQUE(instance_id, path).
          moveCandidatePaths.insert(siblingMatch.relativePath)
          if let siblingScanned = scannedByPath[siblingMatch.relativePath],
            !filesToMatch.contains(where: { $0.relativePath == siblingScanned.relativePath })
          {
            filesToMatch.append(siblingScanned)
          }
          if !missingMappings.contains(where: { $0.bookId == siblingMatch.bookId }) {
            missingMappings.append(siblingMatch)
          }
          displacedBookIds.insert(siblingMatch.bookId)
        }
        if !missingMappings.contains(where: { $0.bookId == candidate.existing.bookId }) {
          missingMappings.append(candidate.existing)
        }
      }
    }
    if !displacedBookIds.isEmpty {
      attemptedFingerprints.removeAll()
    }

    // Pass 1c: genuine in-place replacements keep their book id and progress.
    for candidate in modifiedCandidates where !moveCandidatePaths.contains(candidate.scanned.relativePath) {
      let existing = candidate.existing
      let scanned = candidate.scanned
      let fingerprint = scanned.fingerprint
      do {
        let metadata = try await LocalMetadataExtractor.extract(
          from: scanned.url, fallbackTitle: scanned.url.deletingPathExtension().lastPathComponent)
        try await database.refreshLocalBookContent(
          instanceId: instanceId,
          bookId: existing.bookId,
          fileSize: scanned.fileSize,
          fileMtime: scanned.fileMtime,
          partialHash: precomputedHashes[scanned.relativePath]?.partial ?? "",
          fullHash: candidate.fullHash,
          fileInode: scanned.fileInode,
          metadata: metadata
        )
        try? FileManager.default.removeItem(
          at: BookStorageLayout.bookDirectoryURL(instanceId: instanceId, bookId: existing.bookId))
        await LocalCoverLoader.evictCachedDocument(path: scanned.url.path)
        await CacheManager.clearCache(forBookId: existing.bookId)
        try? await ThumbnailCache.refreshThumbnail(id: existing.bookId, type: .book)
        attemptedFingerprints.insert(fingerprint)
        changedBookIds.append(existing.bookId)
        logger.info("🔄 Refreshed modified local book in place: \(scanned.relativePath)")
      } catch {
        attemptedFingerprints.insert(fingerprint)
        unparseableFingerprints.insert(fingerprint)
        logger.warning(
          "⏭️ Skipping unparseable replacement for \(scanned.relativePath): \(error.diagnosticDescription)")
      }
    }

    // Pass 2: unmapped and displaced files — collect moves/renames by hash,
    // skip duplicates within the same library, or stage new adoptions.
    // Adoptions are written only after applyLocalBookRelocations vacates
    // displaced rows, so a new file at a vacated path cannot hit UNIQUE.
    var pendingRelocations: [LocalBookRelocation] = []
    var adoptedHashes = Set<String>()
    var pendingAdoptions:
      [(
        scanned: ScannedLocalFile,
        hashes: (partial: String, full: String),
        metadata: ExtractedLocalBookMetadata,
        seriesId: String?
      )] = []
    for scanned in filesToMatch {
      let fingerprint = scanned.fingerprint
      let isMoveCandidate = moveCandidatePaths.contains(scanned.relativePath)
      if !isMoveCandidate, attemptedFingerprints.contains(fingerprint) {
        continue
      }
      if unparseableFingerprints.contains(fingerprint) {
        if isMoveCandidate { hadReadFailure = true }
        continue
      }

      let hashes: (partial: String, full: String)
      if let cached = precomputedHashes[scanned.relativePath] {
        hashes = cached
      } else {
        do {
          hashes = try await LocalBookImportWorker.hashes(for: scanned.url)
        } catch {
          hadReadFailure = true
          logger.error(
            "⏭️ Could not read local file \(scanned.relativePath): \(error.diagnosticDescription)")
          continue
        }
      }

      do {
        if let index = missingMappings.firstIndex(where: { $0.fullHash == hashes.full }) {
          let mapping = missingMappings[index]
          let stem = scanned.url.deletingPathExtension().lastPathComponent
          let filenameNumber = LocalFolderScanner.numberSort(from: scanned.url.lastPathComponent)
          var resolvedSeries: String?
          var renameMetadata: ExtractedLocalBookMetadata?
          var keepsMetadataSeriesNumber = false

          if let folder = scanned.seriesFolder {
            resolvedSeries = try await resolveFolderSeries(folder, missingMappings, scannedPaths)
          } else if libraryId != LocalInstance.defaultLibraryId {
            if let existingSeriesId = await database.fetchBookSeriesId(
              instanceId: instanceId, bookId: mapping.bookId),
              await database.fetchLocalSeriesSource(
                instanceId: instanceId, seriesId: existingSeriesId)?.relativePath.hasPrefix("/series/") == true
            {
              resolvedSeries = existingSeriesId
              keepsMetadataSeriesNumber = true
            } else {
              renameMetadata = try? await LocalMetadataExtractor.extract(
                from: scanned.url, fallbackTitle: stem)
            }
          }

          missingMappings.remove(at: index)
          let metadataSeriesTitle = renameMetadata?.seriesGroupingTitle
          let targetSeriesId: String?
          if scanned.seriesFolder != nil {
            targetSeriesId = resolvedSeries
          } else if libraryId != LocalInstance.defaultLibraryId {
            targetSeriesId = metadataSeriesTitle == nil ? mapping.bookId : nil
          } else {
            targetSeriesId = nil
          }
          let targetNumber: Double?
          if keepsMetadataSeriesNumber {
            targetNumber = nil
          } else if metadataSeriesTitle != nil {
            targetNumber = renameMetadata?.numberSort ?? filenameNumber
          } else {
            targetNumber = filenameNumber
          }

          pendingRelocations.append(
            LocalBookRelocation(
              bookId: mapping.bookId,
              newRelativePath: scanned.relativePath,
              newSeriesId: targetSeriesId,
              newSeriesName: scanned.seriesFolder,
              metadataSeriesTitle: metadataSeriesTitle,
              number: targetNumber,
              fileMtime: scanned.fileMtime,
              fileInode: scanned.fileInode
            ))
          continue
        }

        let existingDuplicate = await database.fetchLocalBookFileByFullHash(
          instanceId: instanceId,
          libraryId: libraryId,
          fullHash: hashes.full
        )
        if adoptedHashes.contains(hashes.full) || existingDuplicate != nil {
          attemptedFingerprints.insert(fingerprint)
          continue
        }

        let stem = scanned.url.deletingPathExtension().lastPathComponent
        let metadata: ExtractedLocalBookMetadata
        do {
          metadata = try await LocalMetadataExtractor.extract(from: scanned.url, fallbackTitle: stem)
        } catch {
          attemptedFingerprints.insert(fingerprint)
          unparseableFingerprints.insert(fingerprint)
          logger.warning(
            "⏭️ Skipping unreadable local file \(scanned.relativePath): \(error.diagnosticDescription)")
          continue
        }

        let resolvedSeries: String?
        if let folder = scanned.seriesFolder {
          resolvedSeries = try await resolveFolderSeries(folder, missingMappings, scannedPaths)
        } else {
          resolvedSeries = nil
        }
        adoptedHashes.insert(hashes.full)
        pendingAdoptions.append((scanned, hashes, metadata, resolvedSeries))
      } catch {
        hadReadFailure = true
        logger.error(
          "❌ Failed to index local book \(scanned.relativePath): \(error.diagnosticDescription)")
      }
    }

    // Commit all re-links in one transaction (sentinel-parked to survive
    // swaps and overwrite-moves), and prune displaced books whose former
    // paths were taken over by another book's content.
    let unmatchedDisplacedIds = Array(
      displacedBookIds.filter { bookId in
        missingMappings.contains(where: { $0.bookId == bookId })
      })
    do {
      let appliedMoveIds = try await database.applyLocalBookRelocations(
        pendingRelocations,
        deletingBookIds: hadReadFailure ? [] : unmatchedDisplacedIds,
        parkingBookIds: hadReadFailure ? unmatchedDisplacedIds : [],
        retainingSeriesIds: Set(pendingAdoptions.compactMap(\.seriesId)),
        instanceId: instanceId
      )
      for relocation in pendingRelocations where appliedMoveIds.contains(relocation.bookId) {
        if let scanned = scannedByPath[relocation.newRelativePath] {
          attemptedFingerprints.insert(scanned.fingerprint)
        }
        changedBookIds.append(relocation.bookId)
        logger.info(
          "♻️ Re-linked moved local book \(relocation.bookId) → \(relocation.newRelativePath)")
      }
      for bookId in unmatchedDisplacedIds {
        changedBookIds.append(bookId)
        if hadReadFailure {
          logger.warning("⏸️ Parked displaced local book until a clean scan: \(bookId)")
        } else {
          try? FileManager.default.removeItem(
            at: BookStorageLayout.bookDirectoryURL(instanceId: instanceId, bookId: bookId))
          await CacheManager.clearCache(forBookId: bookId)
          logger.info("🧹 Pruned displaced local book whose path was overwritten: \(bookId)")
        }
      }
    } catch {
      hadReadFailure = true
      logger.error(
        "❌ Failed to apply local book relocations for \(libraryId): \(error.diagnosticDescription)")
    }

    let occupiedBookIds = Set(existingFiles.map(\.bookId)).union(pendingRelocations.map(\.bookId))
    for adoption in pendingAdoptions {
      let scanned = adoption.scanned
      let stem = scanned.url.deletingPathExtension().lastPathComponent
      let bookId: String
      if libraryId == LocalInstance.defaultLibraryId,
        let uuidStem = UUID(uuidString: stem)?.uuidString,
        !occupiedBookIds.contains(uuidStem)
      {
        bookId = uuidStem
      } else {
        bookId = UUID().uuidString
      }
      do {
        let book = try await LocalCatalogWriter.upsertBook(
          bookId: bookId,
          libraryId: libraryId,
          seriesId: adoption.seriesId,
          seriesName: scanned.seriesFolder,
          number: LocalFolderScanner.numberSort(from: scanned.url.lastPathComponent),
          fileName: scanned.url.lastPathComponent,
          fileSize: scanned.fileSize,
          fileMtime: scanned.fileMtime,
          relativePath: scanned.relativePath,
          partialHash: adoption.hashes.partial,
          fullHash: adoption.hashes.full,
          metadata: adoption.metadata,
          metadataSeriesTitle: scanned.seriesFolder == nil ? adoption.metadata.seriesGroupingTitle : nil,
          fileInode: scanned.fileInode
        )
        attemptedFingerprints.insert(scanned.fingerprint)
        changedBookIds.append(book.id)
        logger.info("📚 Adopted local book: \(scanned.relativePath)")
      } catch {
        hadReadFailure = true
        if let seriesId = adoption.seriesId {
          await database.deleteLocalSeriesIfEmpty(instanceId: instanceId, seriesId: seriesId)
        }
        logger.error(
          "❌ Failed to adopt local book \(scanned.relativePath): \(error.diagnosticDescription)")
      }
    }

    // Pass 3: prune confirmed-missing originals.
    if hadReadFailure {
      logger.warning("⏭️ Skipping local prune pass for \(libraryId) because some files could not be read")
    } else {
      for mapping in missingMappings {
        let url = originalURL(mapping.relativePath)
        guard !originalExists(url) else { continue }
        do {
          guard
            try await database.deleteLocalBook(
              instanceId: instanceId,
              bookId: mapping.bookId,
              expectedRelativePath: mapping.relativePath
            ) != nil
          else { continue }
          try? FileManager.default.removeItem(
            at: BookStorageLayout.bookDirectoryURL(instanceId: instanceId, bookId: mapping.bookId))
          await LocalCoverLoader.evictCachedDocument(path: url.path)
          await CacheManager.clearCache(forBookId: mapping.bookId)
          changedBookIds.append(mapping.bookId)
          logger.info("🧹 Pruned missing local book: \(mapping.relativePath)")
        } catch {
          logger.error(
            "❌ Failed to prune missing local book \(mapping.bookId): \(error.diagnosticDescription)")
        }
      }
    }

    return (changedBookIds, true)
  }

  /// Re-analyzes local EPUBs imported before Komga's image-only Divina page
  /// heuristic existed. `epubDivinaCompatible == nil` makes this
  /// self-terminating once every EPUB in a library has been re-parsed.
  private func backfillEpubDivinaAnalysisIfNeeded(
    database: DatabaseOperator,
    instanceId: String
  ) async {
    guard AppConfig.current.isLocal else { return }
    let managedRoot = BookStorageLayout.localLibraryDirectoryURL()
    var changedBookIds = await reanalyzeEpubsNeedingDivinaAnalysis(
      libraryId: LocalInstance.defaultLibraryId,
      database: database,
      urlForFile: { managedRoot.appendingPathComponent($0.relativePath) }
    )

    do {
      let sources = try await database.fetchLocalSources(instanceId: instanceId)
      for source in sources where source.kind == .folder {
        guard let rootURL = try? await LocalFolderAccessManager.shared.retainedRootURL(for: source)
        else { continue }
        let linkedChanged = await reanalyzeEpubsNeedingDivinaAnalysis(
          libraryId: source.libraryId,
          database: database,
          urlForFile: {
            rootURL.appendingPathComponent(
              LocalBookLocation.pathInFolder(
                relativePath: $0.relativePath, libraryId: source.libraryId))
          }
        )
        changedBookIds.append(contentsOf: linkedChanged)
      }
    } catch {
      logger.warning("⏭️ Linked sources unavailable for EPUB Divina backfill: \(error.diagnosticDescription)")
    }

    if !changedBookIds.isEmpty {
      await ContentProjectionNotifier.postBooksAndSeriesDidChange(
        bookIds: changedBookIds,
        instanceId: instanceId,
        reason: .content
      )
    }
  }

  private func reanalyzeEpubsNeedingDivinaAnalysis(
    libraryId: String,
    database: DatabaseOperator,
    urlForFile: (LocalBookFile) -> URL
  ) async -> [String] {
    let instanceId = LocalInstance.instanceId
    let candidates: [KomgaBook]
    do {
      candidates = try await database.fetchLocalEpubsNeedingDivinaAnalysis(
        instanceId: instanceId, libraryId: libraryId)
    } catch {
      logger.warning("⏭️ EPUB Divina backfill query failed for \(libraryId): \(error.diagnosticDescription)")
      return []
    }
    guard !candidates.isEmpty else { return [] }
    let files: [LocalBookFile]
    do {
      files = try await database.fetchLocalBookFiles(
        instanceId: instanceId, libraryId: libraryId)
    } catch {
      logger.warning("⏭️ EPUB Divina backfill files unreadable for \(libraryId): \(error.diagnosticDescription)")
      return []
    }
    let filesByBookId = Dictionary(
      files.map { ($0.bookId, $0) }, uniquingKeysWith: { first, _ in first })

    var changedBookIds: [String] = []
    for book in candidates {
      guard let file = filesByBookId[book.bookId] else { continue }
      let url = urlForFile(file)
      let fingerprint =
        "\(file.relativePath):\(file.fileSize):\(file.fileMtime?.timeIntervalSince1970 ?? 0):\(file.fileInode ?? 0)"
      guard !unparseableFingerprints.contains(fingerprint),
        FileManager.default.fileExists(atPath: url.path)
      else { continue }

      let metadata: ExtractedLocalBookMetadata
      do {
        metadata = try await LocalMetadataExtractor.extract(
          from: url, fallbackTitle: url.deletingPathExtension().lastPathComponent)
      } catch {
        unparseableFingerprints.insert(fingerprint)
        logger.warning("⏭️ Skipping EPUB Divina re-analysis for \(file.relativePath): \(error.diagnosticDescription)")
        continue
      }

      do {
        let layoutChanged = try await database.refreshLocalBookContent(
          instanceId: instanceId,
          bookId: book.bookId,
          fileSize: file.fileSize,
          fileMtime: file.fileMtime,
          partialHash: file.partialHash ?? "",
          fullHash: file.fullHash ?? "",
          fileInode: file.fileInode,
          metadata: metadata
        )
        changedBookIds.append(book.bookId)
        if layoutChanged {
          try? FileManager.default.removeItem(
            at: BookStorageLayout.bookDirectoryURL(instanceId: instanceId, bookId: book.bookId))
          await CacheManager.clearCache(forBookId: book.bookId)
          try? await ThumbnailCache.refreshThumbnail(id: book.bookId, type: .book)
        }
        logger.info("🔍 Re-analyzed local EPUB for Divina compatibility: \(file.relativePath)")
      } catch {
        logger.warning(
          "⏭️ Failed to persist EPUB Divina re-analysis for \(file.relativePath): \(error.diagnosticDescription)")
      }
    }
    return changedBookIds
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
          for file in files {
            let pathInFolder = LocalBookLocation.pathInFolder(
              relativePath: file.relativePath, libraryId: source.libraryId)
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
