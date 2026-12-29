//
// SyncWorker.swift
//
//

import Foundation

actor SyncWorker {
  private let logger = AppLogger(.sync)
  private let syncPageSize = 1000
  private let recentlyReadInitialPageSize = 200
  private let recentlyReadIncrementalPageSize = 20
  /// Last reported read date per `instanceId:bookId`, so a stalled scan marker
  /// re-pulling the same page does not reload the Dashboard repeatedly.
  private var reportedReadDates: [String: Date] = [:]

  func sync(
    request: SyncRequest,
    onProgress: @escaping SyncProgressHandler
  ) async -> SyncResult {
    let session = request.session
    var hasFailures = false

    do {
      let database = try await DatabaseOperator.database()
      let storedLastSyncedAt = await database.getLastSyncedAt(instanceId: request.instanceId)
      let lastSyncedAt: (series: Date, books: Date) =
        request.forceFullSync
        ? (Date(timeIntervalSince1970: 0), Date(timeIntervalSince1970: 0))
        : storedLastSyncedAt
      let syncStartTime = Date()

      logger.info(
        "🔄 Starting sync for instance: \(request.instanceId), forceFullSync: \(request.forceFullSync), seriesLastSynced: \(storedLastSyncedAt.series), booksLastSynced: \(storedLastSyncedAt.books)"
      )

      let cancelledResult = SyncResult(hasFailures: false, readingProgressSynced: false, wasCancelled: true)

      guard session.isActive else { return cancelledResult }
      if !(await syncLibraries(
        instanceId: request.instanceId,
        database: database,
        session: session,
        onProgress: onProgress
      )) {
        hasFailures = true
      }

      guard session.isActive else { return cancelledResult }
      if !(await syncAllCollections(
        instanceId: request.instanceId,
        database: database,
        session: session,
        onProgress: onProgress
      )) {
        hasFailures = true
      }

      guard session.isActive else { return cancelledResult }
      do {
        try await CatalogScan.read(session: session) { scan in
          try await syncSeriesIncremental(
            scan: scan,
            since: lastSyncedAt.series,
            database: database,
            onProgress: onProgress
          )
          try session.requireActive()
          if request.forceFullSync {
            try await reconcileSeriesDeletions(snapshot: scan.snapshot, database: database, onProgress: onProgress)
          }
          try await database.updateSeriesLastSyncedAt(from: scan.snapshot, date: syncStartTime)
        }
      } catch {
        if error is CancellationError || !session.isActive { return cancelledResult }
        hasFailures = true
        logger.error("Failed to sync series: \(error)")
      }

      guard session.isActive else { return cancelledResult }
      if !(await syncAllReadLists(
        instanceId: request.instanceId,
        database: database,
        session: session,
        onProgress: onProgress
      )) {
        hasFailures = true
      }

      guard session.isActive else { return cancelledResult }
      do {
        try await CatalogScan.read(session: session) { scan in
          try await syncBooksIncremental(
            scan: scan,
            since: lastSyncedAt.books,
            database: database,
            onProgress: onProgress
          )
          try session.requireActive()
          if request.forceFullSync {
            try await reconcileBookDeletions(snapshot: scan.snapshot, database: database, onProgress: onProgress)
          }
          try await database.updateBooksLastSyncedAt(from: scan.snapshot, date: syncStartTime)
        }
      } catch {
        if error is CancellationError || !session.isActive { return cancelledResult }
        hasFailures = true
        logger.error("Failed to sync books: \(error)")
      }

      guard session.isActive else { return cancelledResult }
      let readingProgressSynced = await syncReadingProgress(session: session)
      guard session.isActive else { return cancelledResult }

      if !readingProgressSynced { hasFailures = true }
      if hasFailures {
        logger.warning("⚠️ Sync completed with errors for instance: \(request.instanceId)")
      } else {
        logger.info("✅ Sync completed for instance: \(request.instanceId)")
      }

      return SyncResult(
        hasFailures: hasFailures,
        readingProgressSynced: readingProgressSynced
      )
    } catch {
      logger.error("❌ Failed to load sync markers: \(error)")
      return SyncResult(
        hasFailures: true,
        readingProgressSynced: false,
        wasCancelled: !session.isActive
      )
    }
  }

  func syncReadingProgress(session: InstanceSession) async -> Bool {
    guard session.isActive else { return false }
    let instanceId = session.instanceId
    guard let database = await DatabaseOperator.databaseIfConfigured() else {
      logger.error("❌ Failed to get database operator for reading progress sync")
      return false
    }

    do {
      return try await CatalogScan.read(session: session) { scan in
        let marker = AppConfig.recentlyReadRecordTime(instanceId: instanceId)
        // Incremental pulls run on a 30s foreground debounce, so keep the page
        // small; the marker scan paginates when more changed. The initial pull
        // (no marker) fetches a single larger page of recently-read books.
        let pageSize = marker == nil ? recentlyReadInitialPageSize : recentlyReadIncrementalPageSize
        var page = 0
        var shouldContinue = true
        var latestServerReadDate = marker
        var failedLocators = Set<String>()
        var syncedBookIds: [String] = []
        var syncedBooks: [Book] = []
        var deferred = Set<String>()

        while shouldContinue {
          let result = try await BookService.getBooksList(
            search: BookSearch(condition: nil),
            page: page,
            size: pageSize,
            sort: ["readProgress.readDate,desc"],
            session: session
          )

          let books = result.content
          guard !books.isEmpty else { break }

          if let newestInPage = books.compactMap({ $0.readProgress?.readDate }).max() {
            if let currentLatest = latestServerReadDate {
              latestServerReadDate = max(currentLatest, newestInPage)
            } else {
              latestServerReadDate = newestInPage
            }
          }

          let booksToSync: [Book]
          if let marker {
            booksToSync = books.filter { book in
              guard let readDate = book.readProgress?.readDate else { return false }
              return readDate > marker
            }
            let reachedMarker = books.contains { book in
              guard let readDate = book.readProgress?.readDate else { return true }
              return readDate <= marker
            }
            shouldContinue = !result.last && !reachedMarker
          } else {
            booksToSync = books.filter { $0.readProgress?.readDate != nil }
            shouldContinue = false
          }

          if !booksToSync.isEmpty {
            let merge = try await scan.apply(to: database, books: booksToSync)
            try merge.requireCurrent()
            deferred.formUnion(merge.pending)
            let accepted = booksToSync.filter { !merge.pending.contains($0.id) }
            syncedBookIds.append(contentsOf: accepted.map { $0.id })
            syncedBooks.append(contentsOf: accepted)
            let failures = try await refreshDownloadedEpubProgressions(
              books: accepted, database: database, snapshot: scan.snapshot)
            failedLocators.formUnion(failures)
          }

          page += 1
        }

        // Transient locator failures leave the cursor in place without
        // preventing other books on this or later pages from syncing.
        try await database.finishReadingProgressScan(
          failedLocators.isEmpty ? latestServerReadDate : nil, deferred: deferred, from: scan.snapshot)

        if !syncedBookIds.isEmpty {
          await ContentProjectionNotifier.postBooksDidChange(
            bookIds: syncedBookIds,
            reason: .readingProgress
          )
          // The projection updates cards in place; which books the rows hold
          // and their order come from the server. Bind the refresh to this
          // session and skip positions already reported on an earlier pull.
          let instanceId = session.instanceId
          if session.isActive, AppConfig.current.instanceId == instanceId,
            recordNewlySeenProgress(books: syncedBooks, instanceId: instanceId)
          {
            await DashboardSectionRefreshNotifier.postReadStatusChanged(
              source: .auto,
              reason: "Remote read progress pulled"
            )
          }
        }

        logger.debug(
          "📘 Synced latest recently-read progress: count=\(syncedBookIds.count), deferred=\(deferred.count), failedLocators=\(failedLocators.count)"
        )
        return failedLocators.isEmpty
      }
    } catch {
      if error is CancellationError || !session.isActive { return false }
      logger.warning("⚠️ Failed to sync latest recently-read progress: \(error)")
      return false
    }
  }

  /// Records the pulled read dates for `instanceId` and returns whether any book
  /// carries a position not already reported by an earlier pull.
  private func recordNewlySeenProgress(books: [Book], instanceId: String) -> Bool {
    let prefix = "\(instanceId):"
    reportedReadDates = reportedReadDates.filter { $0.key.hasPrefix(prefix) }
    var hasNewProgress = false
    for book in books {
      guard let readDate = book.readProgress?.readDate else { continue }
      let key = prefix + book.id
      if let previous = reportedReadDates[key], previous >= readDate { continue }
      reportedReadDates[key] = readDate
      hasNewProgress = true
    }
    return hasNewProgress
  }

  /// Tolerates clock skew between the server-side readProgress.lastModified
  /// and the client-supplied locator `modified` timestamp, so a locator this
  /// device just uploaded is not immediately re-fetched.
  private let epubProgressionSkewTolerance: TimeInterval = 60

  /// Refreshes cached Readium locators for downloaded, in-progress EPUBs whose
  /// server-side read progress changed. Batch book endpoints only expose
  /// page-based progress, so the locator stored in `epubProgressionRaw` must
  /// be re-fetched per book here; otherwise reopening the book offline resumes
  /// from a stale position.
  private func refreshDownloadedEpubProgressions(
    books: [Book], database: DatabaseOperator, snapshot: CatalogSnapshot
  ) async throws -> Set<String> {
    let instanceId = snapshot.instanceId
    let session = snapshot.session
    let progress = Dictionary(
      books.compactMap { book -> (String, ReadProgress)? in
        guard book.isInProgress, let position = book.readProgress else { return nil }
        return (book.id, position)
      }, uniquingKeysWith: { first, _ in first })
    guard !progress.isEmpty else { return [] }
    let checkpoints = try await database.downloadedEpubProgressions(
      instanceId: instanceId, bookIds: Array(progress.keys))

    var failures = Set<String>()
    var refreshedCount = 0
    for checkpoint in checkpoints {
      try await database.validate(snapshot)
      let id = checkpoint.bookId
      guard checkpoint.progress == progress[id] else { throw CatalogSnapshot.Invalidated() }
      let position = checkpoint.progress
      if case .available(let modified) = checkpoint.cache,
        position.lastModified <= modified.addingTimeInterval(epubProgressionSkewTolerance)
      {
        continue
      }

      let update: EpubProgressionWrite
      do {
        switch await BookService.fetchRemoteWebPubProgression(bookId: id, session: session) {
        case .available(let remote):
          update = .position(bookId: id, progress: position, locator: remote)
        case .missing:
          if let mapped = try await EpubPageProgressionMapper.shared.progression(
            bookId: id, progress: position, session: session)
          {
            update = .position(bookId: id, progress: position, locator: mapped)
          } else if case .unknown = checkpoint.cache {
            update = .fill(checkpoint, nil)
          } else {
            continue
          }
        case .retryableFailure(let error):
          throw error
        case .invalidPayload(let error):
          logger.warning("Ignoring invalid EPUB progression for book \(id): \(error.localizedDescription)")
          continue
        }
      } catch is CancellationError {
        throw CancellationError()
      } catch {
        logger.warning("Failed to refresh EPUB progression for book \(id): \(error.localizedDescription)")
        failures.insert(id)
        continue
      }

      guard try await database.applyEpubProgression(update, from: snapshot) else {
        throw CatalogSnapshot.Invalidated()
      }
      if update.locator != nil { refreshedCount += 1 }
    }

    if refreshedCount > 0 {
      logger.info("📖 Refreshed EPUB progression for \(refreshedCount) downloaded books")
    }
    return failures
  }

  private func syncLibraries(
    instanceId: String,
    database: DatabaseOperator,
    session: InstanceSession,
    onProgress: SyncProgressHandler
  ) async -> Bool {
    await report(.libraries, progress: 0.0, onProgress: onProgress)
    do {
      let libraries = try await LibraryService.getLibraries(session: session)
      let libraryInfos = libraries.map { LibraryInfo(id: $0.id, name: $0.name) }
      try await database.replaceLibraries(libraryInfos, for: instanceId)
      await SyncService.postSidebarProjectionDidChange(instanceId: instanceId)
      logger.info("📚 Synced \(libraries.count) libraries")
      await report(.libraries, progress: 1.0, onProgress: onProgress)
      return true
    } catch {
      if error is CancellationError || !session.isActive { return false }
      logger.error("❌ Failed to sync libraries: \(error)")
      await report(.libraries, progress: 1.0, onProgress: onProgress)
      return false
    }
  }

  private func syncAllCollections(
    instanceId: String,
    database: DatabaseOperator,
    session: InstanceSession,
    onProgress: SyncProgressHandler
  ) async -> Bool {
    await report(.collections, progress: 0.0, onProgress: onProgress)
    do {
      var page = 0
      var hasMore = true
      var totalPages = 1
      var remoteCollectionIds = Set<String>()

      while hasMore {
        let result: Page<SeriesCollection> = try await CollectionService.getCollections(
          page: page,
          size: syncPageSize,
          session: session
        )
        remoteCollectionIds.formUnion(result.content.map(\.id))
        await database.upsertCollections(result.content, instanceId: instanceId)

        totalPages = max(result.totalPages, 1)
        hasMore = !result.last
        page += 1

        await report(
          .collections,
          progress: Double(page) / Double(totalPages),
          onProgress: onProgress
        )
      }

      let deletedCollectionIds = await database.deleteCollectionsNotIn(
        remoteCollectionIds,
        instanceId: instanceId
      )
      await ContentProjectionNotifier.postCollectionsDidChange(collectionIds: deletedCollectionIds)
      if !deletedCollectionIds.isEmpty {
        logger.info("🧹 Removed \(deletedCollectionIds.count) stale collections")
      }
      await SyncService.postSidebarProjectionDidChange(instanceId: instanceId)
      logger.info("📂 Synced collections")
      return true
    } catch {
      if error is CancellationError || !session.isActive { return false }
      logger.error("❌ Failed to sync collections: \(error)")
      await report(.collections, progress: 1.0, onProgress: onProgress)
      return false
    }
  }

  private func syncSeriesIncremental(
    scan: CatalogScan,
    since: Date,
    database: DatabaseOperator,
    onProgress: SyncProgressHandler
  ) async throws {
    let session = scan.snapshot.session
    await report(
      .series,
      progress: 0.0,
      stage: .seriesIncremental,
      onProgress: onProgress
    )
    var page = 0
    var shouldContinue = true

    while shouldContinue {
      let result = try await SeriesService.getSeriesList(
        search: SeriesSearch(condition: nil),
        page: page,
        size: syncPageSize,
        sort: "lastModified,desc",
        session: session
      )

      var itemsToSync: [Series] = []
      for series in result.content {
        if series.lastModified > since {
          itemsToSync.append(series)
        } else {
          shouldContinue = false
          break
        }
      }

      if !itemsToSync.isEmpty {
        try await scan.apply(to: database, series: itemsToSync)
      }

      page += 1
      if result.last {
        shouldContinue = false
      }

      await report(
        .series,
        progress: incrementalProgress(
          processedPages: page,
          totalPages: result.totalPages,
          finished: !shouldContinue
        ),
        stage: .seriesIncremental,
        onProgress: onProgress
      )
    }
    logger.info("📚 Synced series incrementally")
  }

  private func reconcileSeriesDeletions(
    snapshot: CatalogSnapshot,
    database: DatabaseOperator,
    onProgress: SyncProgressHandler
  ) async throws {
    let instanceId = snapshot.instanceId
    let session = snapshot.session
    await report(
      .series,
      progress: 0.0,
      stage: .seriesReconcile,
      onProgress: onProgress
    )
    let localCount = await database.fetchTotalSeriesCount(instanceId: instanceId)
    do {
      let remoteCount = try await fetchRemoteSeriesCountForDeletionReconcile(session: session)
      if localCount <= remoteCount {
        logger.debug(
          "⏭️ Skipped series reconcile: localCount=\(localCount), remoteCount=\(remoteCount)"
        )
        await report(
          .series,
          progress: 1.0,
          stage: .seriesReconcile,
          onProgress: onProgress
        )
        return
      }
    } catch is CancellationError {
      throw CancellationError()
    } catch {
      logger.warning(
        "⚠️ Failed to preflight series reconcile counts, fallback to full scan: \(error)"
      )
    }

    let remoteSeriesIds = try await fetchAllSeriesIdsForDeletionReconcile(
      instanceId: instanceId,
      session: session,
      onProgress: onProgress
    )
    let deletedCount = try await database.deleteSeriesNotIn(
      remoteSeriesIds,
      from: snapshot
    )
    if deletedCount > 0 {
      logger.info("🧹 Removed \(deletedCount) stale series")
    }
  }

  private func syncAllReadLists(
    instanceId: String,
    database: DatabaseOperator,
    session: InstanceSession,
    onProgress: SyncProgressHandler
  ) async -> Bool {
    await report(.readLists, progress: 0.0, onProgress: onProgress)
    do {
      var page = 0
      var hasMore = true
      var totalPages = 1
      var remoteReadListIds = Set<String>()
      var automaticPolicyReadListIds = Set<String>()

      while hasMore {
        let result: Page<ReadList> = try await ReadListService.getReadLists(
          page: page,
          size: syncPageSize,
          session: session
        )
        remoteReadListIds.formUnion(result.content.map(\.id))
        let pagePolicyReadListIds = await database.upsertReadLists(result.content, instanceId: instanceId)
        automaticPolicyReadListIds.formUnion(pagePolicyReadListIds)

        totalPages = max(result.totalPages, 1)
        hasMore = !result.last
        page += 1

        await report(
          .readLists,
          progress: Double(page) / Double(totalPages),
          onProgress: onProgress
        )
      }

      await SyncService.syncAutomaticReadListBooks(Array(automaticPolicyReadListIds), session: session)
      let deletedReadListIds = await database.deleteReadListsNotIn(
        remoteReadListIds,
        instanceId: instanceId
      )
      await ContentProjectionNotifier.postReadListsDidChange(readListIds: deletedReadListIds)
      if !deletedReadListIds.isEmpty {
        logger.info("🧹 Removed \(deletedReadListIds.count) stale read lists")
      }
      await SyncService.postSidebarProjectionDidChange(instanceId: instanceId)
      logger.info("📖 Synced read lists")
      return true
    } catch {
      if error is CancellationError || !session.isActive { return false }
      logger.error("❌ Failed to sync read lists: \(error)")
      await report(.readLists, progress: 1.0, onProgress: onProgress)
      return false
    }
  }

  private func syncBooksIncremental(
    scan: CatalogScan,
    since: Date,
    database: DatabaseOperator,
    onProgress: SyncProgressHandler
  ) async throws {
    let session = scan.snapshot.session
    await report(
      .books,
      progress: 0.0,
      stage: .booksIncremental,
      onProgress: onProgress
    )
    var page = 0
    var shouldContinue = true

    while shouldContinue {
      let result = try await BookService.getBooksList(
        search: BookSearch(condition: nil),
        page: page,
        size: syncPageSize,
        sort: ["lastModified,desc"],
        session: session
      )

      var itemsToSync: [Book] = []
      for book in result.content {
        if book.lastModified > since {
          itemsToSync.append(book)
        } else {
          shouldContinue = false
          break
        }
      }

      if !itemsToSync.isEmpty {
        try await scan.apply(to: database, books: itemsToSync)
      }

      page += 1
      if result.last {
        shouldContinue = false
      }

      await report(
        .books,
        progress: incrementalProgress(
          processedPages: page,
          totalPages: result.totalPages,
          finished: !shouldContinue
        ),
        stage: .booksIncremental,
        onProgress: onProgress
      )
    }
    logger.info("📖 Synced books incrementally")
  }

  private func reconcileBookDeletions(
    snapshot: CatalogSnapshot,
    database: DatabaseOperator,
    onProgress: SyncProgressHandler
  ) async throws {
    let instanceId = snapshot.instanceId
    let session = snapshot.session
    await report(
      .books,
      progress: 0.0,
      stage: .booksReconcile,
      onProgress: onProgress
    )
    let localCount = await database.fetchTotalBooksCount(instanceId: instanceId)
    do {
      let remoteCount = try await fetchRemoteBookCountForDeletionReconcile(session: session)
      if localCount <= remoteCount {
        logger.debug(
          "⏭️ Skipped book reconcile: localCount=\(localCount), remoteCount=\(remoteCount)"
        )
        await report(
          .books,
          progress: 1.0,
          stage: .booksReconcile,
          onProgress: onProgress
        )
        return
      }
    } catch is CancellationError {
      throw CancellationError()
    } catch {
      logger.warning(
        "⚠️ Failed to preflight book reconcile counts, fallback to full scan: \(error)"
      )
    }

    let remoteBookIds = try await fetchAllBookIdsForDeletionReconcile(
      instanceId: instanceId,
      session: session,
      onProgress: onProgress
    )
    let deletedCount = try await database.deleteBooksNotIn(
      remoteBookIds,
      from: snapshot
    )
    if deletedCount > 0 {
      do {
        let cleanupResult = try await OfflineManager.shared.cleanupOrphanedFiles()
        if cleanupResult.deletedCount > 0 {
          logger.info(
            "🧹 Cleaned \(cleanupResult.deletedCount) orphaned offline directories after stale book removal"
          )
        }
      } catch {
        logger.error("❌ Failed to clean offline directories after stale book removal: \(error)")
      }
      logger.info("🧹 Removed \(deletedCount) stale books")
    }
  }

  private func fetchRemoteSeriesCountForDeletionReconcile(session: InstanceSession) async throws -> Int {
    let result = try await SeriesService.getSeriesList(
      search: SeriesSearch(condition: nil),
      page: 0,
      size: 1,
      sort: "lastModified,desc",
      session: session
    )
    return result.totalElements
  }

  private func fetchRemoteBookCountForDeletionReconcile(session: InstanceSession) async throws -> Int {
    let result = try await BookService.getBooksList(
      search: BookSearch(condition: nil),
      page: 0,
      size: 1,
      sort: ["lastModified,desc"],
      session: session
    )
    return result.totalElements
  }

  private func fetchAllSeriesIdsForDeletionReconcile(
    instanceId: String,
    session: InstanceSession,
    onProgress: SyncProgressHandler
  ) async throws -> Set<String> {
    do {
      let result = try await SeriesService.getSeriesList(
        search: SeriesSearch(condition: nil),
        sort: "lastModified,desc",
        unpaged: true,
        session: session
      )
      await report(
        .series,
        progress: 1.0,
        stage: .seriesReconcile,
        onProgress: onProgress
      )
      return Set(result.content.map(\.id))
    } catch is CancellationError {
      throw CancellationError()
    } catch {
      logger.warning("⚠️ Unpaged series reconcile failed, fallback to paged scan: \(error)")
    }

    var page = 0
    var hasMore = true
    var ids = Set<String>()
    while hasMore {
      let result = try await SeriesService.getSeriesList(
        search: SeriesSearch(condition: nil),
        page: page,
        size: syncPageSize,
        sort: "lastModified,desc",
        session: session
      )
      ids.formUnion(result.content.map(\.id))
      hasMore = !result.last
      page += 1
      await report(
        .series,
        progress: min(Double(page) / Double(max(result.totalPages, 1)), 1.0),
        stage: .seriesReconcile,
        onProgress: onProgress
      )
    }
    return ids
  }

  private func fetchAllBookIdsForDeletionReconcile(
    instanceId: String,
    session: InstanceSession,
    onProgress: SyncProgressHandler
  ) async throws -> Set<String> {
    do {
      let result = try await BookService.getBooksList(
        search: BookSearch(condition: nil),
        sort: ["lastModified,desc"],
        unpaged: true,
        session: session
      )
      await report(
        .books,
        progress: 1.0,
        stage: .booksReconcile,
        onProgress: onProgress
      )
      return Set(result.content.map(\.id))
    } catch is CancellationError {
      throw CancellationError()
    } catch {
      logger.warning("⚠️ Unpaged book reconcile failed, fallback to paged scan: \(error)")
    }

    var page = 0
    var hasMore = true
    var ids = Set<String>()
    while hasMore {
      let result = try await BookService.getBooksList(
        search: BookSearch(condition: nil),
        page: page,
        size: syncPageSize,
        sort: ["lastModified,desc"],
        session: session
      )
      ids.formUnion(result.content.map(\.id))
      hasMore = !result.last
      page += 1
      await report(
        .books,
        progress: min(Double(page) / Double(max(result.totalPages, 1)), 1.0),
        stage: .booksReconcile,
        onProgress: onProgress
      )
    }
    return ids
  }

  // Incremental scans stop when they reach the sync marker and the changed
  // count is unknowable upfront, so progress tracks the scanned fraction of
  // the whole library and jumps to 100% when the marker is hit early.
  private func incrementalProgress(
    processedPages: Int,
    totalPages: Int,
    finished: Bool
  ) -> Double {
    if finished { return 1.0 }
    return min(Double(processedPages) / Double(max(totalPages, 1)), 1.0)
  }

  private func report(
    _ phase: SyncPhase,
    progress: Double,
    stage: SyncStage? = nil,
    onProgress: SyncProgressHandler
  ) async {
    await onProgress(
      SyncProgress(
        phase: phase,
        phaseProgress: progress,
        stage: stage
      )
    )
  }
}
