//
// DatabaseOperator+Offline.swift
//
//

import Foundation
import GRDB

extension DatabaseOperator {
  func clearInstanceData(instanceId: String) {
    do {
      try write { db in
        try db.execute(sql: "DELETE FROM \(KomgaBook.databaseTableName) WHERE instance_id = ?", arguments: [instanceId])
        try db.execute(
          sql: "DELETE FROM \(KomgaSeries.databaseTableName) WHERE instance_id = ?", arguments: [instanceId])
        try db.execute(
          sql: "DELETE FROM \(KomgaCollection.databaseTableName) WHERE instance_id = ?", arguments: [instanceId])
        try db.execute(
          sql: "DELETE FROM \(ReadListBookMembership.databaseTableName) WHERE instance_id = ?", arguments: [instanceId])
        try db.execute(
          sql: "DELETE FROM \(ReadListReadingState.databaseTableName) WHERE instance_id = ?", arguments: [instanceId])
        try db.execute(
          sql: "DELETE FROM \(KomgaReadList.databaseTableName) WHERE instance_id = ?", arguments: [instanceId])
        try db.execute(
          sql: "DELETE FROM \(PendingProgress.databaseTableName) WHERE instance_id = ?", arguments: [instanceId])
        try db.execute(
          sql: "DELETE FROM \(EpubBookmark.databaseTableName) WHERE instance_id = ?", arguments: [instanceId])
        // Queued writes and seed flags belong to the removed account; replaying
        // them against a future instance would push stale bookmarks.
        try db.execute(
          sql: "DELETE FROM \(PendingEpubBookmark.databaseTableName) WHERE instance_id = ?",
          arguments: [instanceId])
        try db.execute(
          sql: "DELETE FROM \(EpubBookmarkSyncState.databaseTableName) WHERE instance_id = ?",
          arguments: [instanceId])
        try db.execute(sql: "DELETE FROM epub_local_positions WHERE instance_id = ?", arguments: [instanceId])
        try db.execute(sql: "DELETE FROM local_book_files WHERE instance_id = ?", arguments: [instanceId])
        try db.execute(sql: "DELETE FROM local_sources WHERE instance_id = ?", arguments: [instanceId])
        try db.execute(sql: "DELETE FROM local_series_sources WHERE instance_id = ?", arguments: [instanceId])
        try db.execute(sql: "DELETE FROM manga_translations WHERE instance_id = ?", arguments: [instanceId])
      }
      logger.info("Cleared GRDB entities for instance: \(instanceId)")
    } catch {
      logger.error("Failed to clear instance data: \(error)")
    }
  }

  func fetchHistoricalEventLocalReferences(
    instanceId: String,
    bookIds: Set<String>,
    seriesIds: Set<String>
  ) throws -> HistoricalEventLocalReferences {
    guard !instanceId.isEmpty, !bookIds.isEmpty || !seriesIds.isEmpty else {
      return .empty
    }

    return try read { db in
      var bookNameById: [String: String] = [:]
      if !bookIds.isEmpty {
        let books = try fetchBooksByIds(db: db, ids: Array(bookIds), instanceId: instanceId)
        for book in books {
          bookNameById[book.bookId] = book.metaTitle
        }
      }

      var seriesNameById: [String: String] = [:]
      if !seriesIds.isEmpty {
        let series = try fetchSeriesByIds(db: db, ids: Array(seriesIds), instanceId: instanceId)
        for item in series {
          seriesNameById[item.seriesId] = item.metaTitle
        }
      }

      return HistoricalEventLocalReferences(
        bookNameById: bookNameById,
        seriesNameById: seriesNameById
      )
    }
  }

  func fetchOfflineTaskItems(instanceId: String) throws -> [OfflineTaskItem] {
    guard !instanceId.isEmpty else { return [] }
    return try read { db in
      let books = try KomgaBook.fetchAll(
        db,
        sql: """
          SELECT *
          FROM \(KomgaBook.databaseTableName)
          WHERE instance_id = ?
          AND download_status_raw IN ('pending', 'downloading', 'failed')
          ORDER BY download_at ASC, id ASC
          """,
        arguments: [instanceId]
      )
      return books.map { book in
        OfflineTaskItem(
          id: book.id,
          bookId: book.bookId,
          seriesTitle: book.seriesTitle,
          metaNumber: book.metaNumber,
          metaTitle: book.metaTitle,
          downloadStatusRaw: book.downloadStatusRaw,
          downloadStatus: book.downloadStatus,
          contentKind: book.downloadContentKind
        )
      }
    }
  }

  func fetchOfflineCoverSyncTargets(
    instanceId: String,
    libraryIds: [String] = []
  ) throws -> [OfflineCoverSyncTarget] {
    guard !instanceId.isEmpty else { return [] }
    return try read { db in
      var targets: [OfflineCoverSyncTarget] = []

      var seriesSQL = """
        SELECT series_id
        FROM \(KomgaSeries.databaseTableName)
        WHERE instance_id = ?
        AND is_unavailable = 0
        """
      var seriesArguments: StatementArguments = [instanceId]
      Self.appendSQLInFilter(
        column: "library_id",
        values: libraryIds,
        sql: &seriesSQL,
        arguments: &seriesArguments
      )
      seriesSQL += "\nORDER BY id ASC"
      let seriesIds = try String.fetchAll(
        db,
        sql: seriesSQL,
        arguments: seriesArguments
      )
      targets.append(
        contentsOf: seriesIds.map { OfflineCoverSyncTarget(thumbnailId: $0, type: .series) }
      )

      var bookSQL = """
        SELECT book_id
        FROM \(KomgaBook.databaseTableName)
        WHERE instance_id = ?
        AND is_unavailable = 0
        """
      var bookArguments: StatementArguments = [instanceId]
      Self.appendSQLInFilter(
        column: "library_id",
        values: libraryIds,
        sql: &bookSQL,
        arguments: &bookArguments
      )
      bookSQL += "\nORDER BY id ASC"
      let bookIds = try String.fetchAll(
        db,
        sql: bookSQL,
        arguments: bookArguments
      )
      targets.append(
        contentsOf: bookIds.map { OfflineCoverSyncTarget(thumbnailId: $0, type: .book) }
      )

      let readListIds = try String.fetchAll(
        db,
        sql: """
          SELECT read_list_id
          FROM \(KomgaReadList.databaseTableName)
          WHERE instance_id = ?
          ORDER BY id ASC
          """,
        arguments: [instanceId]
      )
      targets.append(
        contentsOf: readListIds.map { OfflineCoverSyncTarget(thumbnailId: $0, type: .readlist) }
      )

      let collectionIds = try String.fetchAll(
        db,
        sql: """
          SELECT collection_id
          FROM \(KomgaCollection.databaseTableName)
          WHERE instance_id = ?
          ORDER BY id ASC
          """,
        arguments: [instanceId]
      )
      targets.append(
        contentsOf: collectionIds.map {
          OfflineCoverSyncTarget(thumbnailId: $0, type: .collection)
        }
      )

      return targets
    }
  }

  /// Resets books that still count as downloaded although their files are gone,
  /// then recounts their series and read lists, whose policies may queue them again.
  /// Resets books that still count as downloaded although their files are gone, then
  /// recounts their series and read lists. Policies are evaluated only for the active
  /// instance, whose roles `AppConfig.capabilities` reflects; an inactive instance's
  /// policies are re-evaluated when it activates. Returns affected read-list IDs.
  @discardableResult
  func resetLostDownloads(bookIds: [String], instanceId: String) throws -> [String] {
    // Capture identity and roles from one snapshot so a switch mid-transaction can
    // never apply another account's permissions; inactive instances only recount.
    let current = AppConfig.current
    let policyEvaluation: OfflinePolicyEvaluation? =
      current.instanceId == instanceId ? OfflinePolicyEvaluation(current: current) : nil
    return try write { db in
      var books = try fetchBooksByIds(db: db, ids: bookIds, instanceId: instanceId)
        .filter { $0.downloadStatusRaw == "downloaded" }
      for index in books.indices {
        books[index].clearDownload()
        try save(books[index], db: db)
      }
      try recountDownloadAggregates(
        db: db, books: books, instanceId: instanceId, policyEvaluation: policyEvaluation)
      return try fetchReadListIdsContainingBooks(
        db: db, instanceId: instanceId, bookIds: books.map(\.bookId))
    }
  }

  /// Re-evaluates every non-manual series and read-list offline policy for an
  /// instance once it is active with its own roles.
  func reevaluateOfflinePolicies(instanceId: String) throws {
    let current = AppConfig.current
    guard instanceId != LocalInstance.instanceId, current.instanceId == instanceId else { return }
    let evaluation = OfflinePolicyEvaluation(current: current)
    try write { db in
      var seriesList =
        try KomgaSeries
        .filter(
          KomgaSeries.Columns.instanceId == instanceId
            && Column("offline_policy_raw") != OfflinePolicy.manual.storageValue
            && Column("download_status_raw") != "downloaded"
        )
        .fetchAll(db)
      for index in seriesList.indices {
        try syncSeriesDownloadStatus(db: db, series: &seriesList[index], policyEvaluation: evaluation)
        try save(seriesList[index], db: db)
      }
      var readLists =
        try KomgaReadList
        .filter(
          KomgaReadList.Columns.instanceId == instanceId
            && Column("offline_policy_raw") != OfflinePolicy.manual.storageValue
            && Column("download_status_raw") != "downloaded"
        )
        .fetchAll(db)
      for index in readLists.indices {
        try syncReadListDownloadStatus(db: db, readList: &readLists[index], policyEvaluation: evaluation)
        try save(readLists[index], db: db)
      }
    }
  }

  func updateBookDownloadStatus(
    bookId: String,
    instanceId: String,
    status: DownloadStatus,
    downloadAt: Date? = nil,
    downloadedSize: Int64? = nil,
    syncSeriesStatus: Bool = true
  ) throws {
    try write { db in
      guard var book = try fetchBookRecord(db: db, id: bookId, instanceId: instanceId) else { return }
      let oldStatusRaw = book.downloadStatusRaw
      let oldDownloadedSize = book.downloadedSize
      let oldDownloadAt = book.downloadAt
      if case .notDownloaded = status {
        book.clearDownload()
      } else {
        book.downloadStatus = status
      }
      if let downloadAt {
        book.downloadAt = downloadAt
      }
      if let downloadedSize {
        book.downloadedSize = downloadedSize
      }

      try save(book, db: db)

      // Offline policies only queue books that are not downloaded, so a book
      // settling as downloaded gives them nothing to act on and the rollups
      // can move by delta instead of reloading every member book.
      let skipsPolicyRecount = book.downloadStatusRaw == "downloaded"

      guard syncSeriesStatus else { return }
      if var series = try fetchSeriesRecord(db: db, id: book.seriesId, instanceId: instanceId) {
        if series.offlinePolicy == .manual || skipsPolicyRecount {
          try applySeriesDownloadDelta(
            db: db,
            series: &series,
            oldStatusRaw: oldStatusRaw,
            newStatusRaw: book.downloadStatusRaw,
            oldDownloadedSize: oldDownloadedSize,
            newDownloadedSize: book.downloadedSize,
            oldDownloadAt: oldDownloadAt,
            newDownloadAt: book.downloadAt
          )
        } else {
          try syncSeriesDownloadStatus(db: db, series: &series)
        }
        try save(series, db: db)
      }

      let readListIds = try fetchReadListIdsContainingBooks(db: db, instanceId: instanceId, bookIds: [book.bookId])
      var readLists = try fetchReadListsByIds(db: db, ids: readListIds, instanceId: instanceId)
      for index in readLists.indices {
        if readLists[index].offlinePolicy == .manual || skipsPolicyRecount {
          try applyReadListDownloadDelta(
            db: db,
            readList: &readLists[index],
            oldStatusRaw: oldStatusRaw,
            newStatusRaw: book.downloadStatusRaw,
            oldDownloadedSize: oldDownloadedSize,
            newDownloadedSize: book.downloadedSize,
            oldDownloadAt: oldDownloadAt,
            newDownloadAt: book.downloadAt
          )
        } else {
          try syncReadListDownloadStatus(db: db, readList: &readLists[index])
        }
        try save(readLists[index], db: db)
      }
    }
  }

  /// Records a finished download's size only while the stored row is still the same
  /// completed download (matched by status and completion time at GRDB's millisecond
  /// precision), updating series and read-list rollups in the same transaction.
  @discardableResult
  func recordDownloadedSizeIfUnchanged(
    bookId: String,
    instanceId: String,
    completedAt: Date,
    size: Int64
  ) throws -> Bool {
    try write { db in
      guard var book = try fetchBookRecord(db: db, id: bookId, instanceId: instanceId),
        book.downloadStatusRaw == "downloaded",
        let storedAt = book.downloadAt,
        abs(storedAt.timeIntervalSince(completedAt)) < 0.001
      else { return false }
      let oldSize = book.downloadedSize
      book.downloadedSize = size
      try save(book, db: db)

      if var series = try fetchSeriesRecord(db: db, id: book.seriesId, instanceId: instanceId) {
        try applySeriesDownloadDelta(
          db: db,
          series: &series,
          oldStatusRaw: "downloaded",
          newStatusRaw: "downloaded",
          oldDownloadedSize: oldSize,
          newDownloadedSize: size,
          oldDownloadAt: storedAt,
          newDownloadAt: storedAt
        )
        try save(series, db: db)
      }

      let readListIds = try fetchReadListIdsContainingBooks(db: db, instanceId: instanceId, bookIds: [book.bookId])
      var readLists = try fetchReadListsByIds(db: db, ids: readListIds, instanceId: instanceId)
      for index in readLists.indices {
        try applyReadListDownloadDelta(
          db: db,
          readList: &readLists[index],
          oldStatusRaw: "downloaded",
          newStatusRaw: "downloaded",
          oldDownloadedSize: oldSize,
          newDownloadedSize: size,
          oldDownloadAt: storedAt,
          newDownloadAt: storedAt
        )
        try save(readLists[index], db: db)
      }
      return true
    }
  }

  func deleteLocalBookAfterNotFound(bookId: String, instanceId: String) throws {
    try write { db in
      guard let book = try fetchBookRecord(db: db, id: bookId, instanceId: instanceId) else { return }
      let seriesId = book.seriesId
      try removeBookFromCachedReadLists(db: db, bookId: bookId, instanceId: instanceId)
      try KomgaBook.deleteOne(db, key: book.id)
      try syncSeriesDownloadStatus(db: db, seriesId: seriesId, instanceId: instanceId)
    }
  }

  /// A comic or PDF page and its upload intent become durable in one transaction.
  func saveLocalPageProgress(
    source: ReaderProgressSource, page: Int, completed: Bool
  ) throws -> Bool {
    try reconcileReadStatus(instanceId: source.instanceId)
    guard source.isCurrent else { return false }
    let instanceId = source.instanceId
    let bookId = source.bookId
    let now = Date()
    let seriesId = try write { db in
      let seriesId = try setReadingProgress(
        db: db, instanceId: instanceId, bookId: bookId,
        page: page, completed: completed, date: now)
      guard instanceId != LocalInstance.instanceId else { return seriesId }
      let pending = PendingProgress(
        instanceId: instanceId, bookId: bookId,
        page: page, completed: completed, createdAt: now)
      try save(pending, db: db)
      return seriesId
    }
    progressChanged(instanceId: instanceId, bookId: bookId, seriesId: seriesId)
    return true
  }

  private func setReadingProgress(
    db: Database, instanceId: String, bookId: String,
    page: Int, completed: Bool, date: Date
  ) throws -> String? {
    guard var book = try fetchBookRecord(db: db, id: bookId, instanceId: instanceId) else { return nil }
    let oldStatus = book.readStatus
    let createdAt = book.readProgress?.created ?? date
    book.updateReadProgress(
      ReadProgress(
        page: page,
        completed: completed,
        readDate: date,
        created: createdAt,
        lastModified: date
      )
    )
    try save(book, db: db)

    let newStatus = book.readStatus
    if oldStatus != newStatus {
      try updateSeriesReadingCounts(
        db: db,
        seriesId: book.seriesId,
        instanceId: instanceId,
        oldStatus: oldStatus,
        newStatus: newStatus
      )
    }
    return book.seriesId
  }

}

extension DatabaseOperator {
  func syncSeriesDownloadStatus(series: KomgaSeries) {
    do {
      try write { db in
        var series = series
        try syncSeriesDownloadStatus(db: db, series: &series)
        try save(series, db: db)
      }
    } catch {
      logger.error("Failed to sync offline download status: \(error)")
    }
  }

  func syncSeriesDownloadStatus(seriesId: String, instanceId: String) {
    do {
      try write { db in
        try syncSeriesDownloadStatus(db: db, seriesId: seriesId, instanceId: instanceId)
      }
    } catch {
      logger.error("Failed to sync offline download status: \(error)")
    }
  }

  func downloadSeriesOffline(seriesId: String, instanceId: String) async {
    await updateSeriesBooksOffline(seriesId: seriesId, instanceId: instanceId, mode: .all)
  }

  func downloadSeriesUnreadOffline(seriesId: String, instanceId: String, limit: Int) async {
    await updateSeriesBooksOffline(seriesId: seriesId, instanceId: instanceId, mode: .unread(limit: limit))
  }

  /// Commits the removal and returns the book IDs whose files the caller must clean up.
  @discardableResult
  func removeSeriesOffline(
    seriesId: String, instanceId: String, onlyBookIds: Set<String>? = nil
  ) async -> [String] {
    await removeSeriesBooksOffline(
      seriesId: seriesId, instanceId: instanceId, readOnly: false, onlyBookIds: onlyBookIds)
  }

  @discardableResult
  func removeSeriesReadOffline(
    seriesId: String, instanceId: String, onlyBookIds: Set<String>? = nil
  ) async -> [String] {
    await removeSeriesBooksOffline(
      seriesId: seriesId, instanceId: instanceId, readOnly: true, onlyBookIds: onlyBookIds)
  }

  func toggleSeriesDownload(seriesId: String, instanceId: String) async {
    guard let series = try? read({ db in try fetchSeriesRecord(db: db, id: seriesId, instanceId: instanceId) }) else {
      return
    }
    switch series.downloadStatus {
    case .downloaded, .partiallyDownloaded, .pending:
      await OfflineManager.shared.removeSeriesDownloads(seriesId: seriesId, instanceId: instanceId)
    case .notDownloaded, .failed:
      await downloadSeriesOffline(seriesId: seriesId, instanceId: instanceId)
    }
  }

  func updateSeriesOfflinePolicy(
    seriesId: String,
    instanceId: String,
    policy: OfflinePolicy,
    limit: Int? = nil,
    syncSeriesStatus: Bool = true
  ) {
    guard instanceId != LocalInstance.instanceId else { return }
    guard policy == .manual || AppConfig.capabilities.canReadOnline else { return }
    do {
      try write { db in
        guard var series = try fetchSeriesRecord(db: db, id: seriesId, instanceId: instanceId) else {
          return
        }
        series.offlinePolicy = policy
        if let limit {
          series.offlinePolicyLimit = max(0, limit)
        }
        if syncSeriesStatus {
          try syncSeriesDownloadStatus(db: db, series: &series)
        }
        try save(series, db: db)
      }
    } catch {
      logger.error("Failed to update series offline policy: \(error)")
    }
  }

  func syncReadListDownloadStatus(readList: KomgaReadList) {
    do {
      try write { db in
        var readList = readList
        try syncReadListDownloadStatus(db: db, readList: &readList)
        try save(readList, db: db)
      }
    } catch {
      logger.error("Failed to sync offline download status: \(error)")
    }
  }

  func syncReadListDownloadStatus(readListId: String, instanceId: String) {
    do {
      try write { db in
        guard var readList = try fetchReadListRecord(db: db, id: readListId, instanceId: instanceId) else {
          return
        }
        try syncReadListDownloadStatus(db: db, readList: &readList)
        try save(readList, db: db)
      }
    } catch {
      logger.error("Failed to sync offline download status: \(error)")
    }
  }

  /// Resets books to `.notDownloaded` and recounts every series and read list that
  /// contains them in one transaction, optionally flipping their protection sources
  /// to manual first. Returns the IDs actually reset so the caller removes files and
  /// posts notifications only for committed work.
  /// - Parameter eligibleStatuses: when set, books no longer in one of these states
  ///   are left alone (a staged cancellation must not undo a finished download).
  func resetBookDownloads(
    bookIds: [String],
    instanceId: String,
    eligibleStatuses: Set<String>? = nil,
    flipProtectionToManual: Bool
  ) throws -> [String] {
    guard !bookIds.isEmpty else { return [] }
    return try write { db in
      let books = try fetchBooksByIds(db: db, ids: bookIds, instanceId: instanceId)
      let targets = books.filter { book in
        guard book.downloadStatusRaw != "notDownloaded" else { return false }
        return eligibleStatuses?.contains(book.downloadStatusRaw) ?? true
      }
      guard !targets.isEmpty else { return [] }

      if flipProtectionToManual {
        try setOfflineProtectionSourcesToManual(db: db, targetBooks: targets, instanceId: instanceId)
      }
      for var book in targets {
        book.downloadStatus = .notDownloaded
        book.downloadedSize = 0
        book.pagesRaw = nil
        book.tocRaw = nil
        book.webPubManifestRaw = nil
        try save(book, db: db)
      }
      try recountDownloadAggregates(db: db, books: targets, instanceId: instanceId)
      return targets.map(\.bookId)
    }
  }

  func syncReadListsContainingBooks(bookIds: [String], instanceId: String) {
    guard !bookIds.isEmpty else { return }
    do {
      try write { db in
        try syncReadListsContainingBooksInTransaction(db: db, bookIds: bookIds, instanceId: instanceId)
      }
    } catch {
      logger.error("Failed to sync offline download status: \(error)")
    }
  }

  func downloadReadListOffline(readListId: String, instanceId: String) async {
    await updateReadListBooksOffline(readListId: readListId, instanceId: instanceId, mode: .all)
  }

  func downloadReadListUnreadOffline(readListId: String, instanceId: String, limit: Int) async {
    await updateReadListBooksOffline(readListId: readListId, instanceId: instanceId, mode: .unread(limit: limit))
  }

  /// Commits the removal and returns the book IDs whose files the caller must clean up.
  @discardableResult
  func removeReadListOffline(
    readListId: String, instanceId: String, onlyBookIds: Set<String>? = nil
  ) async -> [String] {
    await removeReadListBooksOffline(
      readListId: readListId, instanceId: instanceId, readOnly: false, onlyBookIds: onlyBookIds)
  }

  @discardableResult
  func removeReadListReadOffline(
    readListId: String, instanceId: String, onlyBookIds: Set<String>? = nil
  ) async -> [String] {
    await removeReadListBooksOffline(
      readListId: readListId, instanceId: instanceId, readOnly: true, onlyBookIds: onlyBookIds)
  }

  func updateReadListOfflinePolicy(
    readListId: String,
    instanceId: String,
    policy: OfflinePolicy,
    limit: Int? = nil,
    syncReadListStatus: Bool = true
  ) {
    guard instanceId != LocalInstance.instanceId else { return }
    guard policy == .manual || AppConfig.capabilities.canReadOnline else { return }
    do {
      try write { db in
        guard var readList = try fetchReadListRecord(db: db, id: readListId, instanceId: instanceId) else {
          return
        }
        readList.offlinePolicy = policy
        if let limit {
          readList.offlinePolicyLimit = max(0, limit)
        }
        if syncReadListStatus {
          try syncReadListDownloadStatus(db: db, readList: &readList)
        }
        try save(readList, db: db)
      }
    } catch {
      logger.error("Failed to update read-list offline policy: \(error)")
    }
  }

  func updateOfflineProtectionSourcesToManual(bookIds: [String], instanceId: String) {
    guard !bookIds.isEmpty else { return }
    do {
      try write { db in
        let targetBooks = try fetchBooksByIds(db: db, ids: bookIds, instanceId: instanceId)
        try setOfflineProtectionSourcesToManual(db: db, targetBooks: targetBooks, instanceId: instanceId)
      }
    } catch {
      logger.error("Failed to reset offline protection sources: \(error)")
    }
  }

  private func setOfflineProtectionSourcesToManual(
    db: Database, targetBooks: [KomgaBook], instanceId: String
  ) throws {
    guard !targetBooks.isEmpty else { return }
    let books = try fetchBooks(db: db, instanceId: instanceId)
    let targetBookIds = targetBooks.map(\.bookId)
    let readListSources = try fetchReadListsAndMembershipsContainingBooks(
      db: db,
      instanceId: instanceId,
      bookIds: targetBookIds
    )

    let protectionIndex = OfflineProtectionIndex(
      books: books,
      series: try fetchSeriesByIds(
        db: db,
        ids: Array(Set(targetBooks.map(\.seriesId))),
        instanceId: instanceId
      ),
      readLists: readListSources.readLists,
      readListMemberships: readListSources.memberships
    )
    var protectedSeriesIds = Set<String>()
    var sourceReadListIds = Set<String>()

    for book in targetBooks {
      for source in protectionIndex.sources(for: book) {
        switch source.kind {
        case .series:
          protectedSeriesIds.insert(source.sourceId)
        case .readList:
          sourceReadListIds.insert(source.sourceId)
        }
      }
    }

    for seriesId in protectedSeriesIds {
      guard var series = try fetchSeriesRecord(db: db, id: seriesId, instanceId: instanceId) else { continue }
      series.offlinePolicy = .manual
      try save(series, db: db)
    }

    var mutableReadLists = readListSources.readLists
    for index in mutableReadLists.indices {
      guard sourceReadListIds.contains(mutableReadLists[index].readListId) else { continue }
      mutableReadLists[index].offlinePolicy = .manual
      try save(mutableReadLists[index], db: db)
    }
  }
}

extension DatabaseOperator {
  enum OfflineQueueMode {
    case all
    case unread(limit: Int)
  }

  /// Every write that queues books announces them, so the rows that show them
  /// follow even while downloads are paused. Only after the enclosing transaction
  /// commits: a rolled-back write must not be announced, and rows read the new status.
  func announceQueuedBooks(db: Database, bookIds: [String], instanceId: String) {
    guard !bookIds.isEmpty else { return }
    db.afterNextTransaction { _ in
      Task {
        await ContentProjectionNotifier.postBooksAndSeriesDidChange(
          bookIds: bookIds, instanceId: instanceId, reason: .downloadStatus)
      }
    }
  }

  func syncSeriesDownloadStatus(
    db: Database, seriesId: String, instanceId: String,
    policyEvaluation: OfflinePolicyEvaluation? = .current
  ) throws {
    guard var series = try fetchSeriesRecord(db: db, id: seriesId, instanceId: instanceId) else { return }
    try syncSeriesDownloadStatus(db: db, series: &series, policyEvaluation: policyEvaluation)
    try save(series, db: db)
  }

  /// Rollups are written back by the caller, so a failed member read must abort
  /// the transaction rather than count as an empty series.
  func syncSeriesDownloadStatus(
    db: Database, series: inout KomgaSeries, policyEvaluation: OfflinePolicyEvaluation? = .current
  ) throws {
    let books = try fetchBooks(db: db, instanceId: series.instanceId, seriesId: series.seriesId)
    applySeriesDownloadSummary(series: &series, books: books)

    // Policy-driven queueing changes member statuses; recount so the saved summary
    // reflects them, mirroring `syncReadListDownloadStatus`.
    guard try handlePolicyActions(db: db, series: series, books: books, policyEvaluation: policyEvaluation)
    else { return }
    let updatedBooks = try fetchBooks(db: db, instanceId: series.instanceId, seriesId: series.seriesId)
    applySeriesDownloadSummary(series: &series, books: updatedBooks)
  }

  private func applySeriesDownloadSummary(series: inout KomgaSeries, books: [KomgaBook]) {
    let downloadedCount = books.filter { $0.downloadStatusRaw == "downloaded" }.count
    let pendingCount = books.filter { $0.downloadStatusRaw == "pending" }.count
    let failedCount = books.filter { $0.downloadStatusRaw == "failed" }.count

    series.downloadedBooks = downloadedCount
    series.pendingBooks = pendingCount
    series.downloadedSize = books.reduce(0) { $0 + $1.downloadedSize }
    series.downloadAt = books.compactMap(\.downloadAt).max()

    if downloadedCount == series.booksCount {
      series.downloadStatusRaw = "downloaded"
    } else if pendingCount > 0 {
      series.downloadStatusRaw = "pending"
    } else if failedCount > 0 {
      series.downloadStatusRaw = "failed"
    } else {
      series.downloadStatusRaw = "notDownloaded"
    }
  }

  @discardableResult
  func handlePolicyActions(
    db: Database, series: KomgaSeries, books: [KomgaBook],
    policyEvaluation: OfflinePolicyEvaluation? = .current
  ) throws -> Bool {
    guard let policyEvaluation, policyEvaluation.instanceId == series.instanceId else { return false }
    let policy = series.offlinePolicy
    let capabilities = policyEvaluation.capabilities
    guard policy != .manual, capabilities.canReadOnline else { return false }

    var books = books
    var needsSyncQueue = false
    var queuedBookIds: [String] = []
    let policyLimit = max(0, series.offlinePolicyLimit)
    let sortedBooks =
      books
      .filter { !$0.isUnavailable }
      .sorted(by: KomgaBook.seriesOfflinePolicySort)
    var allowedUnreadIds = Set<String>()
    if policyLimit > 0, policy == .unreadOnly {
      let unreadBooks = sortedBooks.filter { $0.progressCompleted != true }
      allowedUnreadIds = Set(unreadBooks.prefix(policyLimit).map(\.bookId))
    }
    let now = Date.now

    let indexById = Dictionary(
      books.enumerated().map { ($0.element.id, $0.offset) },
      uniquingKeysWith: { first, _ in first }
    )

    for (sortedIndex, sourceBook) in sortedBooks.enumerated() {
      guard let index = indexById[sourceBook.id] else { continue }
      let isRead = books[index].progressCompleted ?? false
      let isDownloaded = books[index].downloadStatusRaw == "downloaded"
      let isPending = books[index].downloadStatusRaw == "pending"
      let isFailed = books[index].downloadStatusRaw == "failed"

      var shouldBeOffline: Bool
      switch policy {
      case .manual:
        shouldBeOffline = (isDownloaded || isPending)
      case .unreadOnly:
        if isRead {
          shouldBeOffline = false
        } else if policyLimit > 0 {
          shouldBeOffline = allowedUnreadIds.contains(books[index].bookId)
        } else {
          shouldBeOffline = true
        }
      case .all:
        shouldBeOffline = true
      }

      if shouldBeOffline {
        if !isDownloaded && !isPending && !isFailed,
          capabilities.canDownload(books[index].downloadContentKind)
        {
          books[index].downloadStatusRaw = "pending"
          books[index].downloadAt = now.addingTimeInterval(Double(sortedIndex) * 0.001)
          try save(books[index], db: db)
          needsSyncQueue = true
          queuedBookIds.append(books[index].bookId)
        }
      }
    }
    // Recount only: a series queue must not recursively evaluate shared read-list policies.
    try syncReadListsContainingBooksInTransaction(
      db: db, bookIds: queuedBookIds, instanceId: series.instanceId, policyEvaluation: nil)
    announceQueuedBooks(db: db, bookIds: queuedBookIds, instanceId: series.instanceId)

    if needsSyncQueue {
      // Only after the enclosing transaction commits, so a later rollback never
      // schedules downloads for writes that did not land.
      let instanceId = series.instanceId
      db.afterNextTransaction {
        _ in
        OfflineManager.shared.triggerSync(instanceId: instanceId)
      }
    }
    return needsSyncQueue
  }

  @discardableResult
  func handlePolicyActions(
    db: Database, readList: KomgaReadList, books: [KomgaBook],
    policyEvaluation: OfflinePolicyEvaluation? = .current
  ) throws -> Bool {
    guard let policyEvaluation, policyEvaluation.instanceId == readList.instanceId else { return false }
    let policy = readList.offlinePolicy
    let capabilities = policyEvaluation.capabilities
    guard policy != .manual, capabilities.canReadOnline else { return false }

    var books = books
    var needsSyncQueue = false
    var seriesIdsToSync = Set<String>()
    var queuedBookIds: [String] = []
    let policyLimit = max(0, readList.offlinePolicyLimit)
    let sortedBooks = books.filter { !$0.isUnavailable }
    var allowedUnreadIds = Set<String>()
    if policyLimit > 0, policy == .unreadOnly {
      let unreadBooks = sortedBooks.filter { $0.progressCompleted != true }
      allowedUnreadIds = Set(unreadBooks.prefix(policyLimit).map(\.bookId))
    }
    let now = Date.now

    let indexById = Dictionary(
      books.enumerated().map { ($0.element.id, $0.offset) },
      uniquingKeysWith: { first, _ in first }
    )

    for (sortedIndex, sourceBook) in sortedBooks.enumerated() {
      guard let index = indexById[sourceBook.id] else { continue }
      let isRead = books[index].progressCompleted ?? false
      let isDownloaded = books[index].downloadStatusRaw == "downloaded"
      let isPending = books[index].downloadStatusRaw == "pending"
      let isFailed = books[index].downloadStatusRaw == "failed"

      var shouldBeOffline: Bool
      switch policy {
      case .manual:
        shouldBeOffline = isDownloaded || isPending
      case .unreadOnly:
        if isRead {
          shouldBeOffline = false
        } else if policyLimit > 0 {
          shouldBeOffline = allowedUnreadIds.contains(books[index].bookId)
        } else {
          shouldBeOffline = true
        }
      case .all:
        shouldBeOffline = true
      }

      if shouldBeOffline {
        if !isDownloaded && !isPending && !isFailed,
          capabilities.canDownload(books[index].downloadContentKind)
        {
          books[index].downloadStatusRaw = "pending"
          books[index].downloadAt = now.addingTimeInterval(Double(sortedIndex) * 0.001)
          try save(books[index], db: db)
          needsSyncQueue = true
          seriesIdsToSync.insert(books[index].seriesId)
          queuedBookIds.append(books[index].bookId)
        }
      }
    }

    // Recount only: a read-list queue must not recursively evaluate other policies.
    for seriesId in seriesIdsToSync {
      try syncSeriesDownloadStatus(
        db: db, seriesId: seriesId, instanceId: readList.instanceId, policyEvaluation: nil)
    }
    try syncReadListsContainingBooksInTransaction(
      db: db,
      bookIds: queuedBookIds,
      instanceId: readList.instanceId,
      excludingReadListId: readList.readListId,
      policyEvaluation: nil
    )
    announceQueuedBooks(db: db, bookIds: queuedBookIds, instanceId: readList.instanceId)

    if needsSyncQueue {
      // Only after the enclosing transaction commits (see the series policy above).
      let instanceId = readList.instanceId
      db.afterNextTransaction {
        _ in
        OfflineManager.shared.triggerSync(instanceId: instanceId)
      }
    }

    return needsSyncQueue
  }

  func applySeriesDownloadDelta(
    db: Database,
    series: inout KomgaSeries,
    oldStatusRaw: String,
    newStatusRaw: String,
    oldDownloadedSize: Int64,
    newDownloadedSize: Int64,
    oldDownloadAt: Date?,
    newDownloadAt: Date?
  ) throws {
    // The delta tracks only downloaded/pending counts; a failure anywhere
    // needs a full recount.
    if oldStatusRaw == "failed" || newStatusRaw == "failed"
      || series.downloadStatusRaw == "failed"
    {
      try syncSeriesDownloadStatus(db: db, series: &series)
      return
    }

    let wasDownloaded = oldStatusRaw == "downloaded"
    let isDownloaded = newStatusRaw == "downloaded"
    let wasPending = oldStatusRaw == "pending"
    let isPending = newStatusRaw == "pending"

    var downloadedCount = series.downloadedBooks
    var pendingCount = series.pendingBooks
    var downloadedSize = series.downloadedSize

    if wasDownloaded && !isDownloaded {
      downloadedCount -= 1
      downloadedSize -= oldDownloadedSize
    } else if !wasDownloaded && isDownloaded {
      downloadedCount += 1
      downloadedSize += newDownloadedSize
    } else if wasDownloaded && isDownloaded && oldDownloadedSize != newDownloadedSize {
      downloadedSize += (newDownloadedSize - oldDownloadedSize)
    }

    if wasPending && !isPending {
      pendingCount -= 1
    } else if !wasPending && isPending {
      pendingCount += 1
    }

    if downloadedCount < 0 || pendingCount < 0
      || downloadedCount > series.booksCount
      || pendingCount > series.booksCount
    {
      try syncSeriesDownloadStatus(db: db, series: &series)
      return
    }

    series.downloadedBooks = max(0, downloadedCount)
    series.pendingBooks = max(0, pendingCount)
    series.downloadedSize = max(0, downloadedSize)

    if let newDownloadAt, series.downloadAt == nil || newDownloadAt > series.downloadAt! {
      series.downloadAt = newDownloadAt
    } else if let oldDownloadAt, oldDownloadAt == series.downloadAt, newDownloadAt == nil {
      try syncSeriesDownloadStatus(db: db, series: &series)
      return
    }

    if downloadedCount == series.booksCount {
      series.downloadStatusRaw = "downloaded"
    } else if pendingCount > 0 {
      series.downloadStatusRaw = "pending"
    } else {
      series.downloadStatusRaw = "notDownloaded"
    }
  }

  func syncReadListDownloadStatus(
    db: Database, readList: inout KomgaReadList, policyEvaluation: OfflinePolicyEvaluation? = .current
  ) throws {
    let bookIds = readList.bookIds
    guard !bookIds.isEmpty else {
      readList.downloadedBooks = 0
      readList.pendingBooks = 0
      readList.downloadedSize = 0
      readList.downloadAt = nil
      readList.downloadStatusRaw = "notDownloaded"
      return
    }

    let books = try fetchBooksByIds(db: db, ids: bookIds, instanceId: readList.instanceId)
    applyReadListDownloadSummary(readList: &readList, books: books, totalCount: bookIds.count)

    guard try handlePolicyActions(db: db, readList: readList, books: books, policyEvaluation: policyEvaluation)
    else {
      return
    }

    let updatedBooks = try fetchBooksByIds(db: db, ids: bookIds, instanceId: readList.instanceId)
    applyReadListDownloadSummary(readList: &readList, books: updatedBooks, totalCount: bookIds.count)
  }

  func applyReadListDownloadSummary(readList: inout KomgaReadList, books: [KomgaBook], totalCount: Int) {
    let downloadedBooks = books.filter { $0.downloadStatusRaw == "downloaded" }
    let pendingCount = books.filter { $0.downloadStatusRaw == "pending" || $0.downloadStatusRaw == "downloading" }.count
    let failedCount = books.filter { $0.downloadStatusRaw == "failed" }.count

    readList.downloadedBooks = downloadedBooks.count
    readList.pendingBooks = pendingCount
    readList.downloadedSize = downloadedBooks.reduce(0) { $0 + $1.downloadedSize }
    readList.downloadAt = downloadedBooks.compactMap(\.downloadAt).max()

    if readList.downloadedBooks == totalCount && totalCount > 0 {
      readList.downloadStatusRaw = "downloaded"
    } else if pendingCount > 0 {
      readList.downloadStatusRaw = "pending"
    } else if failedCount > 0 {
      readList.downloadStatusRaw = "failed"
    } else if readList.downloadedBooks > 0 {
      readList.downloadStatusRaw = "partiallyDownloaded"
    } else {
      readList.downloadStatusRaw = "notDownloaded"
    }
  }

  func applyReadListDownloadDelta(
    db: Database,
    readList: inout KomgaReadList,
    oldStatusRaw: String,
    newStatusRaw: String,
    oldDownloadedSize: Int64,
    newDownloadedSize: Int64,
    oldDownloadAt: Date?,
    newDownloadAt: Date?
  ) throws {
    // The delta tracks only downloaded/pending counts; a failure anywhere
    // needs a full recount.
    if oldStatusRaw == "failed" || newStatusRaw == "failed"
      || readList.downloadStatusRaw == "failed"
    {
      try syncReadListDownloadStatus(db: db, readList: &readList)
      return
    }

    let wasDownloaded = oldStatusRaw == "downloaded"
    let isDownloaded = newStatusRaw == "downloaded"
    let wasPending = oldStatusRaw == "pending"
    let isPending = newStatusRaw == "pending"

    var downloadedCount = readList.downloadedBooks
    var pendingCount = readList.pendingBooks
    var downloadedSize = readList.downloadedSize

    if wasDownloaded && !isDownloaded {
      downloadedCount -= 1
      downloadedSize -= oldDownloadedSize
    } else if !wasDownloaded && isDownloaded {
      downloadedCount += 1
      downloadedSize += newDownloadedSize
    } else if wasDownloaded && isDownloaded && oldDownloadedSize != newDownloadedSize {
      downloadedSize += (newDownloadedSize - oldDownloadedSize)
    }

    if wasPending && !isPending {
      pendingCount -= 1
    } else if !wasPending && isPending {
      pendingCount += 1
    }

    if downloadedCount < 0 || pendingCount < 0
      || downloadedCount > readList.bookIds.count
      || pendingCount > readList.bookIds.count
    {
      try syncReadListDownloadStatus(db: db, readList: &readList)
      return
    }

    readList.downloadedBooks = max(0, downloadedCount)
    readList.pendingBooks = max(0, pendingCount)
    readList.downloadedSize = max(0, downloadedSize)

    if isDownloaded, let newDownloadAt {
      if readList.downloadAt == nil || newDownloadAt > readList.downloadAt! {
        readList.downloadAt = newDownloadAt
      }
    } else if downloadedCount == 0 {
      readList.downloadAt = nil
    } else if let oldDownloadAt, oldDownloadAt == readList.downloadAt {
      try syncReadListDownloadStatus(db: db, readList: &readList)
      return
    }

    let totalCount = readList.bookIds.count
    if downloadedCount == totalCount && totalCount > 0 {
      readList.downloadStatusRaw = "downloaded"
    } else if pendingCount > 0 {
      readList.downloadStatusRaw = "pending"
    } else if downloadedCount > 0 {
      readList.downloadStatusRaw = "partiallyDownloaded"
    } else {
      readList.downloadStatusRaw = "notDownloaded"
    }
  }

  func removeBookFromCachedReadLists(db: Database, bookId: String, instanceId: String) throws {
    var readLists = try fetchReadLists(db: db, instanceId: instanceId)
    for index in readLists.indices where readLists[index].bookIds.contains(bookId) {
      readLists[index].bookIds = readLists[index].bookIds.filter { $0 != bookId }
      try replaceReadListBookMemberships(db: db, readList: readLists[index])
      try syncReadListDownloadStatus(db: db, readList: &readLists[index])
      try save(readLists[index], db: db)
    }
  }

  func shouldKeepBookDueToOtherPolicies(
    book: KomgaBook,
    protectionIndex: OfflineProtectionIndex,
    excludeSeriesId: String? = nil,
    excludeReadListId: String? = nil
  ) -> Bool {
    protectionIndex.sources(for: book).contains { source in
      switch source.kind {
      case .series:
        return source.sourceId != excludeSeriesId
      case .readList:
        return source.sourceId != excludeReadListId
      }
    }
  }

  /// Books an explicit offline request targets: mode-eligible, permitted for this
  /// account, not excluded by auto-delete-read, and not already downloaded.
  private static func requestedOfflineBookIds(books: [KomgaBook], mode: OfflineQueueMode) -> [String] {
    let capabilities = AppConfig.capabilities
    var eligible = books
    if case .unread(let limit) = mode {
      let unreadBooks = eligible.filter { $0.progressCompleted != true }
      let limitValue = max(0, limit)
      let targetIds = Set((limitValue > 0 ? Array(unreadBooks.prefix(limitValue)) : unreadBooks).map(\.bookId))
      eligible = eligible.filter { targetIds.contains($0.bookId) }
    }
    return eligible.compactMap { book in
      guard capabilities.canDownload(book.downloadContentKind),
        !(AppConfig.offlineAutoDeleteRead && book.progressCompleted == true),
        book.downloadStatusRaw != "downloaded"
      else { return nil }
      return book.bookId
    }
  }

  func updateSeriesBooksOffline(seriesId: String, instanceId: String, mode: OfflineQueueMode) async {
    let capabilities = AppConfig.capabilities
    guard instanceId != LocalInstance.instanceId, capabilities.canReadOnline else {
      return
    }
    do {
      // Supersede staged cancellations before writing so an Undo expiring mid-write
      // cannot cancel books this request is queueing. Sorted like the write below so
      // the unread limit picks the same books.
      let preRequested = try read { db in
        Self.requestedOfflineBookIds(
          books: try fetchBooks(db: db, instanceId: instanceId, seriesId: seriesId)
            .sorted(by: KomgaBook.seriesOfflinePolicySort),
          mode: mode)
      }
      await OfflineManager.shared.cancelPendingDeletions(forBookIds: preRequested, instanceId: instanceId)
      var shouldTriggerSync = false
      var affectedBookIds: [String] = []
      try write { db in
        guard var series = try fetchSeriesRecord(db: db, id: seriesId, instanceId: instanceId) else {
          return
        }
        series.offlinePolicy = .manual
        var books = try fetchBooks(db: db, instanceId: instanceId, seriesId: seriesId)
          .sorted(by: KomgaBook.seriesOfflinePolicySort)
        if case .unread(let limit) = mode {
          let unreadBooks = books.filter { $0.progressCompleted != true }
          let limitValue = max(0, limit)
          let targetIds = Set((limitValue > 0 ? Array(unreadBooks.prefix(limitValue)) : unreadBooks).map(\.bookId))
          books = books.filter { targetIds.contains($0.bookId) }
        }

        // Restrict to the IDs whose staged cancellations were superseded above, so a
        // selection change across the await never queues an un-superseded book.
        let allowedIds = Set(preRequested)
        let now = Date.now
        for index in books.indices where allowedIds.contains(books[index].bookId) {
          guard capabilities.canDownload(books[index].downloadContentKind),
            !(AppConfig.offlineAutoDeleteRead && books[index].progressCompleted == true)
          else { continue }
          if books[index].downloadStatusRaw != "downloaded" && books[index].downloadStatusRaw != "pending" {
            books[index].downloadStatusRaw = "pending"
            books[index].downloadAt = now.addingTimeInterval(Double(index) * 0.001)
            try save(books[index], db: db)
            shouldTriggerSync = true
            affectedBookIds.append(books[index].bookId)
          }
        }
        try syncSeriesDownloadStatus(db: db, series: &series)
        try syncReadListsContainingBooksInTransaction(db: db, bookIds: affectedBookIds, instanceId: instanceId)
        try save(series, db: db)
        announceQueuedBooks(db: db, bookIds: affectedBookIds, instanceId: instanceId)
      }
      if shouldTriggerSync {
        OfflineManager.shared.triggerSync(instanceId: instanceId)
      }
    } catch {
      logger.error("Failed to update series offline queue: \(error)")
    }
  }

  func fetchCollectionDownloadSummary(collectionId: String, instanceId: String) -> SeriesDownloadStatus {
    (try? read { db in
      guard
        let collection = try fetchCollectionRecord(db: db, id: collectionId, instanceId: instanceId),
        !collection.seriesIds.isEmpty
      else { return .notDownloaded }
      let memberSeries = try fetchSeriesByIds(db: db, ids: collection.seriesIds, instanceId: instanceId)
      // A member without a stored series has no book count, so it counts as one missing book.
      let knownSeriesIds = Set(memberSeries.map(\.seriesId))
      let unknownMembers = Set(collection.seriesIds).subtracting(knownSeriesIds).count
      let total = memberSeries.reduce(unknownMembers) { $0 + $1.booksCount }
      let downloaded = memberSeries.reduce(0) { $0 + $1.downloadedBooks }
      let pending = memberSeries.reduce(0) { $0 + $1.pendingBooks }
      let hasFailed = memberSeries.contains { $0.downloadStatusRaw == "failed" }
      guard total > 0 else { return .notDownloaded }
      if downloaded >= total { return .downloaded }
      if pending > 0 { return .pending(downloaded: downloaded, pending: pending, total: total) }
      if hasFailed { return .failed }
      if downloaded > 0 { return .partiallyDownloaded(downloaded: downloaded, total: total) }
      return .notDownloaded
    }) ?? .notDownloaded
  }

  func fetchCollectionDownloadedBookIds(
    collectionId: String, instanceId: String, readOnly: Bool
  ) -> [String] {
    (try? read { db in
      guard let collection = try fetchCollectionRecord(db: db, id: collectionId, instanceId: instanceId) else {
        return []
      }
      var result: [String] = []
      for seriesId in collection.seriesIds {
        let books = try fetchBooks(db: db, instanceId: instanceId, seriesId: seriesId)
          .filter { $0.downloadStatusRaw == "downloaded" && (!readOnly || $0.progressCompleted == true) }
        result.append(contentsOf: books.map(\.bookId))
      }
      return result
    }) ?? []
  }

  func fetchCollectionDownloadTaskBookIds(collectionId: String, instanceId: String) -> [String] {
    (try? read { db in
      guard let collection = try fetchCollectionRecord(db: db, id: collectionId, instanceId: instanceId) else {
        return []
      }
      var result: [String] = []
      for seriesId in collection.seriesIds {
        let books = try fetchBooks(db: db, instanceId: instanceId, seriesId: seriesId)
          .filter { ["pending", "downloading", "failed"].contains($0.downloadStatusRaw) }
        result.append(contentsOf: books.map(\.bookId))
      }
      return result
    }) ?? []
  }

  /// Returns the number of newly queued books, throwing on database failure so
  /// callers don't report a write error as "nothing to queue". A member without a
  /// stored series is queued too: the download queue backfills its row.
  func downloadCollectionOffline(
    collectionId: String, instanceId: String, mode: OfflineQueueMode
  ) async throws -> Int {
    let capabilities = AppConfig.capabilities
    guard instanceId != LocalInstance.instanceId, capabilities.canReadOnline else { return 0 }
    let affectedBookIds: [String]
    do {
      // Supersede staged cancellations before writing (see `updateSeriesBooksOffline`).
      let preRequested: [String] = try read { db in
        guard let collection = try fetchCollectionRecord(db: db, id: collectionId, instanceId: instanceId) else {
          return []
        }
        return try collection.seriesIds.flatMap { seriesId in
          Self.requestedOfflineBookIds(
            books: try fetchBooks(db: db, instanceId: instanceId, seriesId: seriesId)
              .sorted(by: KomgaBook.seriesOfflinePolicySort),
            mode: mode)
        }
      }
      await OfflineManager.shared.cancelPendingDeletions(forBookIds: preRequested, instanceId: instanceId)
      affectedBookIds = try write { db in
        guard let collection = try fetchCollectionRecord(db: db, id: collectionId, instanceId: instanceId) else {
          return []
        }
        var queuedBookIds: [String] = []
        var affectedSeriesIds = Set<String>()
        // Restrict to the IDs whose staged cancellations were superseded above.
        let allowedIds = Set(preRequested)
        let now = Date.now
        var queueOrder = 0
        for seriesId in collection.seriesIds {
          var books = try fetchBooks(db: db, instanceId: instanceId, seriesId: seriesId)
            .sorted(by: KomgaBook.seriesOfflinePolicySort)
          if case .unread(let limit) = mode {
            let unreadBooks = books.filter { $0.progressCompleted != true }
            let limitValue = max(0, limit)
            let targetIds = Set(
              (limitValue > 0 ? Array(unreadBooks.prefix(limitValue)) : unreadBooks).map(\.bookId))
            books = books.filter { targetIds.contains($0.bookId) }
          }
          for index in books.indices where allowedIds.contains(books[index].bookId) {
            guard capabilities.canDownload(books[index].downloadContentKind),
              !(AppConfig.offlineAutoDeleteRead && books[index].progressCompleted == true)
            else { continue }
            if books[index].downloadStatusRaw != "downloaded" && books[index].downloadStatusRaw != "pending" {
              books[index].downloadStatusRaw = "pending"
              books[index].downloadError = nil
              books[index].downloadAt = now.addingTimeInterval(Double(queueOrder) * 0.001)
              queueOrder += 1
              try save(books[index], db: db)
              queuedBookIds.append(books[index].bookId)
              affectedSeriesIds.insert(seriesId)
            }
          }
        }
        for seriesId in affectedSeriesIds {
          try syncSeriesDownloadStatus(db: db, seriesId: seriesId, instanceId: instanceId)
        }
        try syncReadListsContainingBooksInTransaction(db: db, bookIds: queuedBookIds, instanceId: instanceId)
        announceQueuedBooks(db: db, bookIds: queuedBookIds, instanceId: instanceId)
        return queuedBookIds
      }
    } catch {
      logger.error("Failed to update collection offline queue: \(error)")
      throw error
    }
    if !affectedBookIds.isEmpty {
      OfflineManager.shared.triggerSync(instanceId: instanceId)
    }
    return affectedBookIds.count
  }

  /// Ids of a series' downloaded books, mirroring the removal candidate set
  /// (minus other-policy protection); `readOnly` keeps only completed ones.
  func fetchSeriesDownloadedBookIds(seriesId: String, instanceId: String, readOnly: Bool) -> [String] {
    (try? read { db in
      var books = try fetchBooks(db: db, instanceId: instanceId, seriesId: seriesId)
        .filter { $0.downloadStatusRaw == "downloaded" }
      if readOnly {
        books = books.filter { $0.progressCompleted == true }
      }
      return books.map(\.bookId)
    }) ?? []
  }

  /// Ids of a series' active or failed download tasks (never completed downloads).
  func fetchSeriesDownloadTaskBookIds(seriesId: String, instanceId: String) -> [String] {
    (try? read { db in
      try fetchBooks(db: db, instanceId: instanceId, seriesId: seriesId)
        .filter { ["pending", "downloading", "failed"].contains($0.downloadStatusRaw) }
        .map(\.bookId)
    }) ?? []
  }

  /// Ids of a read list's active or failed download tasks (never completed downloads).
  func fetchReadListDownloadTaskBookIds(readListId: String, instanceId: String) -> [String] {
    (try? read { db in
      guard let readList = try fetchReadListRecord(db: db, id: readListId, instanceId: instanceId) else {
        return []
      }
      return try fetchBooksByIds(db: db, ids: readList.bookIds, instanceId: instanceId)
        .filter { ["pending", "downloading", "failed"].contains($0.downloadStatusRaw) }
        .map(\.bookId)
    }) ?? []
  }

  /// Ids of a read list's downloaded books, mirroring the removal candidate set
  /// (minus other-policy protection); `readOnly` keeps only completed ones.
  func fetchReadListDownloadedBookIds(readListId: String, instanceId: String, readOnly: Bool) -> [String] {
    (try? read { db in
      guard let readList = try fetchReadListRecord(db: db, id: readListId, instanceId: instanceId) else {
        return []
      }
      var books = try fetchBooksByIds(db: db, ids: readList.bookIds, instanceId: instanceId)
        .filter { $0.downloadStatusRaw == "downloaded" }
      if readOnly {
        books = books.filter { $0.progressCompleted == true }
      }
      return books.map(\.bookId)
    }) ?? []
  }

  /// `onlyBookIds` bounds the removal to a staged set (undoable deletions): books
  /// downloaded after staging are left alone.
  private func removeSeriesBooksOffline(
    seriesId: String, instanceId: String, readOnly: Bool, onlyBookIds: Set<String>? = nil
  ) async -> [String] {
    do {
      var bookIdsToRemove: [String] = []
      var affectedBookIds: [String] = []
      try write { db in
        guard var series = try fetchSeriesRecord(db: db, id: seriesId, instanceId: instanceId) else {
          return
        }
        series.offlinePolicy = .manual
        var books = try fetchBooks(db: db, instanceId: instanceId, seriesId: seriesId)
        let readListSources = try fetchReadListsAndMembershipsContainingBooks(
          db: db,
          instanceId: instanceId,
          bookIds: books.map(\.bookId)
        )
        let protectionIndex = OfflineProtectionIndex(
          books: try fetchBooks(db: db, instanceId: instanceId),
          series: [series],
          readLists: readListSources.readLists,
          readListMemberships: readListSources.memberships
        )
        for index in books.indices {
          if readOnly && books[index].progressCompleted != true {
            continue
          }
          if let onlyBookIds, !onlyBookIds.contains(books[index].bookId) {
            continue
          }
          if shouldKeepBookDueToOtherPolicies(
            book: books[index],
            protectionIndex: protectionIndex,
            excludeSeriesId: series.seriesId
          ) {
            continue
          }
          books[index].downloadStatusRaw = "notDownloaded"
          books[index].downloadError = nil
          books[index].downloadAt = nil
          books[index].downloadedSize = 0
          books[index].pagesRaw = nil
          books[index].tocRaw = nil
          books[index].webPubManifestRaw = nil
          try save(books[index], db: db)
          bookIdsToRemove.append(books[index].bookId)
          affectedBookIds.append(books[index].bookId)
        }
        try syncSeriesDownloadStatus(db: db, series: &series)
        try syncReadListsContainingBooksInTransaction(db: db, bookIds: affectedBookIds, instanceId: instanceId)
        try save(series, db: db)
      }
      return bookIdsToRemove
    } catch {
      logger.error("Failed to remove series offline books: \(error)")
      return []
    }
  }

  func updateReadListBooksOffline(readListId: String, instanceId: String, mode: OfflineQueueMode) async {
    let capabilities = AppConfig.capabilities
    guard instanceId != LocalInstance.instanceId, capabilities.canReadOnline else {
      return
    }
    do {
      // Supersede staged cancellations before writing (see `updateSeriesBooksOffline`).
      let preRequested: [String] = try read { db in
        guard let readList = try fetchReadListRecord(db: db, id: readListId, instanceId: instanceId) else {
          return []
        }
        return Self.requestedOfflineBookIds(
          books: try fetchBooksByIds(db: db, ids: readList.bookIds, instanceId: instanceId), mode: mode)
      }
      await OfflineManager.shared.cancelPendingDeletions(forBookIds: preRequested, instanceId: instanceId)
      var shouldTriggerSync = false
      var affectedBookIds: [String] = []
      try write { db in
        guard var readList = try fetchReadListRecord(db: db, id: readListId, instanceId: instanceId) else {
          return
        }
        var seriesIdsToSync = Set<String>()
        readList.offlinePolicy = .manual
        var books = try fetchBooksByIds(db: db, ids: readList.bookIds, instanceId: instanceId)
        if case .unread(let limit) = mode {
          let unreadBooks = books.filter { $0.progressCompleted != true }
          let limitValue = max(0, limit)
          let targetIds = Set((limitValue > 0 ? Array(unreadBooks.prefix(limitValue)) : unreadBooks).map(\.bookId))
          books = books.filter { targetIds.contains($0.bookId) }
        }
        // Restrict to the IDs whose staged cancellations were superseded above.
        let allowedIds = Set(preRequested)
        let now = Date.now
        for index in books.indices where allowedIds.contains(books[index].bookId) {
          guard capabilities.canDownload(books[index].downloadContentKind),
            !(AppConfig.offlineAutoDeleteRead && books[index].progressCompleted == true)
          else { continue }
          if books[index].downloadStatusRaw != "downloaded" && books[index].downloadStatusRaw != "pending" {
            books[index].downloadStatusRaw = "pending"
            books[index].downloadAt = now.addingTimeInterval(Double(index) * 0.001)
            try save(books[index], db: db)
            shouldTriggerSync = true
            seriesIdsToSync.insert(books[index].seriesId)
            affectedBookIds.append(books[index].bookId)
          }
        }
        for seriesId in seriesIdsToSync {
          try syncSeriesDownloadStatus(db: db, seriesId: seriesId, instanceId: instanceId)
        }
        try syncReadListsContainingBooksInTransaction(
          db: db,
          bookIds: affectedBookIds,
          instanceId: instanceId,
          excludingReadListId: readList.readListId
        )
        try syncReadListDownloadStatus(db: db, readList: &readList)
        try save(readList, db: db)
        announceQueuedBooks(db: db, bookIds: affectedBookIds, instanceId: instanceId)
      }
      if shouldTriggerSync {
        OfflineManager.shared.triggerSync(instanceId: instanceId)
      }
    } catch {
      logger.error("Failed to update read-list offline queue: \(error)")
    }
  }

  /// `onlyBookIds` bounds the removal to a staged set (undoable deletions): books
  /// downloaded after staging are left alone.
  private func removeReadListBooksOffline(
    readListId: String, instanceId: String, readOnly: Bool, onlyBookIds: Set<String>? = nil
  ) async -> [String] {
    do {
      var bookIdsToRemove: [String] = []
      var affectedBookIds: [String] = []
      try write { db in
        guard var readList = try fetchReadListRecord(db: db, id: readListId, instanceId: instanceId) else {
          return
        }
        var seriesIdsToSync = Set<String>()
        readList.offlinePolicy = .manual
        var books = try fetchBooksByIds(db: db, ids: readList.bookIds, instanceId: instanceId)
        let readListSources = try fetchReadListsAndMembershipsContainingBooks(
          db: db,
          instanceId: instanceId,
          bookIds: books.map(\.bookId)
        )
        let protectionIndex = OfflineProtectionIndex(
          books: try fetchBooks(db: db, instanceId: instanceId),
          series: try fetchSeriesByIds(
            db: db,
            ids: Array(Set(books.map(\.seriesId))),
            instanceId: instanceId
          ),
          readLists: readListSources.readLists,
          readListMemberships: readListSources.memberships
        )
        for index in books.indices {
          if readOnly && books[index].progressCompleted != true {
            continue
          }
          if let onlyBookIds, !onlyBookIds.contains(books[index].bookId) {
            continue
          }
          if shouldKeepBookDueToOtherPolicies(
            book: books[index],
            protectionIndex: protectionIndex,
            excludeReadListId: readList.readListId
          ) {
            continue
          }
          books[index].downloadStatusRaw = "notDownloaded"
          books[index].downloadError = nil
          books[index].downloadAt = nil
          books[index].downloadedSize = 0
          books[index].pagesRaw = nil
          books[index].tocRaw = nil
          books[index].webPubManifestRaw = nil
          try save(books[index], db: db)
          bookIdsToRemove.append(books[index].bookId)
          seriesIdsToSync.insert(books[index].seriesId)
          affectedBookIds.append(books[index].bookId)
        }
        for seriesId in seriesIdsToSync {
          try syncSeriesDownloadStatus(db: db, seriesId: seriesId, instanceId: instanceId)
        }
        try syncReadListsContainingBooksInTransaction(
          db: db,
          bookIds: affectedBookIds,
          instanceId: instanceId,
          excludingReadListId: readList.readListId
        )
        try syncReadListDownloadStatus(db: db, readList: &readList)
        try save(readList, db: db)
      }
      return bookIdsToRemove
    } catch {
      logger.error("Failed to remove read-list offline books: \(error)")
      return []
    }
  }
}
