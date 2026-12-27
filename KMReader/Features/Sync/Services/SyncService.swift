//
// SyncService.swift
//
//

import Foundation
import OSLog

extension Notification.Name {
  static let sidebarProjectionDidChange = Notification.Name("SidebarProjectionDidChange")
}

nonisolated enum SyncService {

  private static let logger = AppLogger(.sync)
  private static let syncPageSize = 1000

  static func postSidebarProjectionDidChange(instanceId: String) async {
    await MainActor.run {
      NotificationCenter.default.post(
        name: .sidebarProjectionDidChange,
        object: nil,
        userInfo: ["instanceId": instanceId]
      )
    }
  }

  static func syncAll(instanceId: String) async {
    logger.info("🔄 Starting full sync for instance: \(instanceId)")
    await syncLibraries(instanceId: instanceId)
    await syncCollections(instanceId: instanceId)
    await syncReadLists(instanceId: instanceId)
    await syncDashboard(instanceId: instanceId)
    logger.info("✅ Full sync completed for instance: \(instanceId)")
  }

  static func syncLibraries(instanceId: String) async {
    do {
      let database = try await DatabaseOperator.database()
      let libraries = try await LibraryService.getLibraries()
      let libraryInfos = libraries.map { LibraryInfo(id: $0.id, name: $0.name) }
      try await database.replaceLibraries(libraryInfos, for: instanceId)
      await postSidebarProjectionDidChange(instanceId: instanceId)
      logger.info("📚 Synced \(libraries.count) libraries")
    } catch {
      logger.error("❌ Failed to sync libraries: \(error)")
    }
  }

  static func syncCollections(instanceId: String) async {
    let session = APIClient.shared.session
    guard session.instanceId == instanceId, session.isActive else { return }
    do {
      let database = try await DatabaseOperator.database()
      var page = 0
      var hasMore = true
      var remoteCollectionIds = Set<String>()
      while hasMore {
        let result: Page<SeriesCollection> = try await CollectionService.getCollections(
          page: page, size: syncPageSize, session: session)
        try session.requireActive()
        remoteCollectionIds.formUnion(result.content.map(\.id))
        await database.upsertCollections(result.content, instanceId: instanceId)
        hasMore = !result.last
        page += 1
      }
      try session.requireActive()
      let deletedCollectionIds = await database.deleteCollectionsNotIn(
        remoteCollectionIds,
        instanceId: instanceId
      )
      await ContentProjectionNotifier.postCollectionsDidChange(collectionIds: deletedCollectionIds)
      await postSidebarProjectionDidChange(instanceId: instanceId)
      if !deletedCollectionIds.isEmpty {
        logger.info("🧹 Removed \(deletedCollectionIds.count) stale collections")
      }
      logger.info("📂 Synced collections")
    } catch {
      logger.error("❌ Failed to sync collections: \(error)")
    }
  }

  static func syncReadLists(instanceId: String) async {
    let session = APIClient.shared.session
    guard session.instanceId == instanceId, session.isActive else { return }
    do {
      let database = try await DatabaseOperator.database()
      var page = 0
      var hasMore = true
      var remoteReadListIds = Set<String>()
      var automaticPolicyReadListIds = Set<String>()
      while hasMore {
        let result: Page<ReadList> = try await ReadListService.getReadLists(
          page: page, size: syncPageSize, session: session)
        try session.requireActive()
        remoteReadListIds.formUnion(result.content.map(\.id))
        let pagePolicyReadListIds = await database.upsertReadLists(result.content, instanceId: instanceId)
        automaticPolicyReadListIds.formUnion(pagePolicyReadListIds)
        hasMore = !result.last
        page += 1
      }
      await syncAutomaticReadListBooks(Array(automaticPolicyReadListIds), session: session)
      guard session.isActive else { return }
      let deletedReadListIds = await database.deleteReadListsNotIn(
        remoteReadListIds,
        instanceId: instanceId
      )
      await ContentProjectionNotifier.postReadListsDidChange(readListIds: deletedReadListIds)
      await postSidebarProjectionDidChange(instanceId: instanceId)
      if !deletedReadListIds.isEmpty {
        logger.info("🧹 Removed \(deletedReadListIds.count) stale read lists")
      }
      logger.info("📖 Synced readlists")
    } catch {
      logger.error("❌ Failed to sync readlists: \(error)")
    }
  }

  static func syncSeries(libraryId: String, instanceId: String) async {
    let session = APIClient.shared.session
    guard session.instanceId == instanceId, session.isActive else { return }
    do {
      let database = try await DatabaseOperator.database()
      var page = 0
      var hasMore = true
      let filters = SeriesSearchFilters(libraryIds: [libraryId])
      let condition = SeriesSearch.buildCondition(filters: filters)
      let search = SeriesSearch(condition: condition)
      while hasMore {
        let result = try await SeriesService.getSeriesList(
          search: search, page: page, size: syncPageSize, session: session)
        try session.requireActive()
        await database.upsertSeriesList(result.content, instanceId: instanceId)
        hasMore = !result.last
        page += 1
      }
      logger.info("📚 Synced series for library \(libraryId)")
    } catch {
      logger.error("❌ Failed to sync series for library \(libraryId): \(error)")
    }
  }

  static func syncSeriesPage(
    libraryIds: [String]?,
    page: Int,
    size: Int,
    searchTerm: String?,
    browseOpts: SeriesBrowseOptions?,
    session: InstanceSession? = nil
  ) async throws -> Page<Series> {
    let session = session ?? InstanceSession.current
    let database = try await DatabaseOperator.database()
    let result = try await SeriesService.getSeries(
      libraryIds: libraryIds,
      page: page,
      size: size,
      browseOpts: browseOpts ?? SeriesBrowseOptions(),
      searchTerm: searchTerm,
      session: session
    )

    try session.requireActive()
    await database.upsertSeriesList(result.content, instanceId: session.instanceId)

    return result
  }

  /// Passes only when a 404 is the server's own answer, so nothing stored on the device is
  /// deleted because a proxy answered for a stopped server. A session or route change in
  /// the meantime cancels the deletion.
  private static func confirmNotFound(session: InstanceSession) async throws {
    let failedAt = ContinuousClock.now
    let isAnswering = await ServerEndpointProbeService.isServerAnswering(session, failedAt: failedAt)
    try Task.checkCancellation()
    guard APIClient.shared.isActive(session) else { throw CancellationError() }
    guard isAnswering else {
      throw APIError.httpError(
        code: 404, message: "The server itself did not answer", url: nil, response: nil, request: nil)
    }
  }

  /// Background refresh loops pass `deletesMissingItem: false` so a run of missing items
  /// never fans out into one liveness probe per item.
  static func syncSeriesDetail(
    seriesId: String,
    session: InstanceSession = .current,
    deletesMissingItem: Bool = true
  ) async throws -> Series {
    let database = try await DatabaseOperator.database()
    do {
      let series = try await SeriesService.getOneSeries(id: seriesId, session: session)
      try session.requireActive()
      await database.upsertSeries(dto: series, instanceId: session.instanceId)
      return series
    } catch APIError.notFound {
      if deletesMissingItem {
        try await confirmNotFound(session: session)
        let instanceId = session.instanceId
        let item = try? await database.fetchSeriesDisplayItem(seriesId: seriesId, instanceId: instanceId)
        await database.deleteSeries(id: seriesId, instanceId: instanceId)
        await ContentProjectionNotifier.postSeriesDidChange(
          seriesId: seriesId,
          libraryId: item?.series.libraryId,
          refreshDelay: 0
        )
      }
      throw APIError.notFound(message: "Series not found", url: nil, response: nil, request: nil)
    }
  }

  static func syncNewSeries(libraryIds: [String]?, page: Int, size: Int) async throws -> Page<Series> {
    let session = InstanceSession.current
    let database = try await DatabaseOperator.database()
    let result = try await SeriesService.getNewSeries(
      libraryIds: libraryIds, page: page, size: size, session: session)
    try session.requireActive()
    await database.upsertSeriesList(result.content, instanceId: session.instanceId)
    return result
  }

  static func syncUpdatedSeries(libraryIds: [String]?, page: Int, size: Int) async throws -> Page<Series> {
    let session = InstanceSession.current
    let database = try await DatabaseOperator.database()
    let result = try await SeriesService.getUpdatedSeries(
      libraryIds: libraryIds, page: page, size: size, session: session)
    try session.requireActive()
    await database.upsertSeriesList(result.content, instanceId: session.instanceId)
    return result
  }

  static func syncBooks(
    seriesId: String,
    page: Int,
    size: Int,
    browseOpts: BookBrowseOptions? = nil,
  ) async throws -> Page<Book> {
    let session = InstanceSession.current
    let database = try await DatabaseOperator.database()
    let result = try await BookService.getBooks(
      seriesId: seriesId,
      page: page,
      size: size,
      browseOpts: browseOpts ?? BookBrowseOptions(),
      session: session
    )
    try session.requireActive()
    await database.upsertBooks(result.content, instanceId: session.instanceId)
    return result
  }

  static func syncBooksList(
    search: BookSearch,
    page: Int,
    size: Int,
    sort: String?
  ) async throws -> Page<Book> {
    let session = InstanceSession.current
    let database = try await DatabaseOperator.database()
    let result = try await BookService.getBooksList(
      search: search,
      page: page,
      size: size,
      sort: sort.map { [$0] },
      session: session
    )

    try session.requireActive()
    await database.upsertBooks(result.content, instanceId: session.instanceId)

    return result
  }

  static func syncBrowseBooks(
    libraryIds: [String]?,
    page: Int,
    size: Int,
    searchTerm: String?,
    browseOpts: BookBrowseOptions,
    session: InstanceSession? = nil
  ) async throws -> Page<Book> {
    let session = session ?? InstanceSession.current
    let database = try await DatabaseOperator.database()
    let result = try await BookService.getBrowseBooks(
      libraryIds: libraryIds,
      page: page,
      size: size,
      browseOpts: browseOpts,
      searchTerm: searchTerm,
      session: session
    )

    try session.requireActive()
    await database.upsertBooks(result.content, instanceId: session.instanceId)

    return result
  }

  static func syncBooksOnDeck(libraryIds: [String]?, page: Int, size: Int) async throws -> Page<Book> {
    let session = InstanceSession.current
    let database = try await DatabaseOperator.database()
    let result = try await BookService.getBooksOnDeck(
      libraryIds: libraryIds, page: page, size: size, session: session)
    try session.requireActive()
    await database.upsertBooks(result.content, instanceId: session.instanceId)
    return result
  }

  static func syncRecentlyReadBooks(libraryIds: [String]?, page: Int, size: Int) async throws -> Page<Book> {
    let session = InstanceSession.current
    let database = try await DatabaseOperator.database()
    let result = try await BookService.getRecentlyReadBooks(
      libraryIds: libraryIds, page: page, size: size, session: session)
    try session.requireActive()
    await database.upsertBooks(result.content, instanceId: session.instanceId)
    return result
  }

  static func syncRecentlyAddedBooks(libraryIds: [String]?, page: Int, size: Int) async throws -> Page<
    Book
  > {
    let session = InstanceSession.current
    let database = try await DatabaseOperator.database()
    let result = try await BookService.getRecentlyAddedBooks(
      libraryIds: libraryIds, page: page, size: size, session: session)
    try session.requireActive()
    await database.upsertBooks(result.content, instanceId: session.instanceId)
    return result
  }

  static func syncRecentlyReleasedBooks(libraryIds: [String]?, page: Int, size: Int) async throws -> Page<
    Book
  > {
    let session = InstanceSession.current
    let database = try await DatabaseOperator.database()
    let result = try await BookService.getRecentlyReleasedBooks(
      libraryIds: libraryIds, page: page, size: size, session: session)
    try session.requireActive()
    await database.upsertBooks(result.content, instanceId: session.instanceId)
    return result
  }

  /// Sync all books for a series (all pages) - used before offline policy operations.
  /// Bound to `session`: leaving the server cancels the next page.
  static func syncAllSeriesBooks(
    seriesId: String, session: InstanceSession = .current
  ) async throws {
    let database = try await DatabaseOperator.database()
    var page = 0
    var hasMore = true

    while hasMore {
      let result = try await BookService.getBooks(
        seriesId: seriesId,
        page: page,
        size: syncPageSize,
        browseOpts: BookBrowseOptions(),
        session: session
      )
      try session.requireActive()
      await database.upsertBooks(result.content, instanceId: session.instanceId)
      hasMore = !result.last
      page += 1
    }
    logger.info("📚 Synced all books for series \(seriesId)")
  }

  /// Sync all series for a collection (all pages) - used before queueing its downloads.
  /// Bound to `session`: leaving the server cancels the next page.
  static func syncAllCollectionSeries(
    collectionId: String, session: InstanceSession = .current
  ) async throws {
    var page = 0
    var hasMore = true

    while hasMore {
      let result = try await syncCollectionSeries(
        collectionId: collectionId,
        page: page,
        size: syncPageSize,
        browseOpts: CollectionSeriesBrowseOptions(),
        libraryIds: nil,
        session: session
      )
      hasMore = !result.last
      page += 1
    }
    logger.info("📚 Synced all series for collection \(collectionId)")
  }

  /// Sync all books for a readlist (all pages) - used before offline policy operations.
  /// Bound to `session`: leaving the server cancels the next page.
  static func syncAllReadListBooks(
    readListId: String, session: InstanceSession = .current
  ) async throws {
    let database = try await DatabaseOperator.database()
    var page = 0
    var hasMore = true
    var bookIds: [String] = []

    while hasMore {
      let result = try await ReadListService.getReadListBooks(
        readListId: readListId,
        page: page,
        size: syncPageSize,
        browseOpts: ReadListBookBrowseOptions(),
        libraryIds: nil,
        session: session
      )
      try session.requireActive()
      await database.upsertBooks(result.content, instanceId: session.instanceId)
      bookIds.append(contentsOf: result.content.map(\.id))
      hasMore = !result.last
      page += 1
    }
    try session.requireActive()
    await database.replaceReadListBookIds(
      readListId: readListId, instanceId: session.instanceId, bookIds: bookIds)
    logger.info("📖 Synced all books for readlist \(readListId)")
  }

  /// Background refresh loops pass `deletesMissingItem: false` so a run of missing items
  /// never fans out into one liveness probe per item.
  static func syncBook(
    bookId: String,
    session: InstanceSession = .current,
    deletesMissingItem: Bool = true
  ) async throws -> Book {
    let database = try await DatabaseOperator.database()
    do {
      let book = try await BookService.getBook(id: bookId, session: session)
      try session.requireActive()
      let instanceId = session.instanceId
      await database.upsertBook(dto: book, instanceId: instanceId)
      // The stored book can be ahead: progress waiting for upload survives the refresh.
      let stored = await database.fetchBook(id: bookId, instanceId: instanceId)
      try session.requireActive()
      return stored ?? book
    } catch APIError.notFound {
      if deletesMissingItem {
        try await confirmNotFound(session: session)
        let instanceId = session.instanceId
        let item = try? await database.fetchBookDisplayItem(bookId: bookId, instanceId: instanceId)
        await database.deleteBook(id: bookId, instanceId: instanceId)
        await ContentProjectionNotifier.postBookAndSeriesDidChange(
          bookId: bookId,
          instanceId: instanceId,
          seriesId: item?.seriesId,
          libraryId: item?.book.libraryId,
          refreshDelay: 0
        )
      }
      throw APIError.notFound(message: "Book not found", url: nil, response: nil, request: nil)
    }
  }

  static func syncBookAndSeries(bookId: String, seriesId: String) async throws {
    let session = InstanceSession.current
    let database = try await DatabaseOperator.database()
    async let bookTask = BookService.getBook(id: bookId, session: session)
    async let seriesTask = SeriesService.getOneSeries(id: seriesId, session: session)

    let book = try await bookTask
    let series = try await seriesTask

    try session.requireActive()
    let instanceId = session.instanceId
    await database.upsertBook(dto: book, instanceId: instanceId)
    await database.upsertSeries(dto: series, instanceId: instanceId)
  }

  /// Batch sync multiple books and series concurrently with a single commit
  static func syncVisitedItems(
    bookIds: Set<String>,
    seriesIds: Set<String>,
    session: InstanceSession = .current
  ) async {
    guard !session.isLocal, session.isActive else { return }
    guard !bookIds.isEmpty || !seriesIds.isEmpty else { return }

    do {
      let database = try await DatabaseOperator.database()
      let instanceId = session.instanceId

      // Fetch all books and series concurrently
      await withTaskGroup(of: Void.self) { group in
        for bookId in bookIds {
          group.addTask {
            do {
              let book = try await BookService.getBook(id: bookId, session: session)
              try session.requireActive()
              await database.upsertBook(dto: book, instanceId: instanceId)
            } catch {
              // Silently ignore individual fetch failures
            }
          }
        }

        for seriesId in seriesIds {
          group.addTask {
            do {
              let series = try await SeriesService.getOneSeries(id: seriesId, session: session)
              try session.requireActive()
              await database.upsertSeries(dto: series, instanceId: instanceId)
            } catch {
              // Silently ignore individual fetch failures
            }
          }
        }
      }

      // Single commit after all fetches complete
    } catch {
      logger.error("❌ Failed to sync visited items: \(error)")
    }
  }

  static func syncCollections(
    libraryIds: [String]?,
    page: Int,
    size: Int,
    sort: String?,
    search: String?
  ) async throws -> Page<SeriesCollection> {
    let session = InstanceSession.current
    let database = try await DatabaseOperator.database()
    let result = try await CollectionService.getCollections(
      libraryIds: libraryIds,
      page: page,
      size: size,
      sort: sort,
      search: search,
      session: session
    )
    try session.requireActive()
    await database.upsertCollections(result.content, instanceId: session.instanceId)
    return result
  }

  static func syncCollection(
    id: String, session: InstanceSession = .current
  ) async throws -> SeriesCollection {
    let database = try await DatabaseOperator.database()
    let instanceId = session.instanceId
    do {
      let collection = try await CollectionService.getCollection(id: id, session: session)
      try session.requireActive()
      await database.upsertCollection(dto: collection, instanceId: instanceId)
      await postSidebarProjectionDidChange(instanceId: instanceId)
      return collection
    } catch APIError.notFound {
      try await confirmNotFound(session: session)
      await database.deleteCollection(id: id, instanceId: instanceId)
      await ContentProjectionNotifier.postCollectionDidChange(collectionId: id, refreshDelay: 0)
      await postSidebarProjectionDidChange(instanceId: instanceId)
      throw APIError.notFound(message: "Collection not found", url: nil, response: nil, request: nil)
    }
  }

  static func syncSeriesCollections(seriesId: String) async {
    do {
      let database = try await DatabaseOperator.database()
      let session = InstanceSession.current
      let collections = try await SeriesService.getSeriesCollections(
        seriesId: seriesId, session: session)
      try session.requireActive()
      let instanceId = session.instanceId
      await database.upsertCollections(collections, instanceId: instanceId)
      // Update the series' cached collectionIds
      let collectionIds = collections.map { $0.id }
      await database.updateSeriesCollectionIds(
        seriesId: seriesId, collectionIds: collectionIds, instanceId: instanceId)
    } catch {
      logger.error("❌ Failed to sync series collections: \(error)")
    }
  }

  static func syncCollectionSeries(
    collectionId: String,
    page: Int,
    size: Int,
    browseOpts: CollectionSeriesBrowseOptions,
    libraryIds: [String]?,
    ordered: Bool = true,
    session: InstanceSession = .current
  ) async throws -> Page<Series> {
    let database = try await DatabaseOperator.database()
    let result = try await CollectionService.getCollectionSeries(
      collectionId: collectionId,
      page: page,
      size: size,
      browseOpts: browseOpts,
      libraryIds: libraryIds,
      ordered: ordered,
      session: session
    )
    try session.requireActive()
    await database.upsertSeriesList(result.content, instanceId: session.instanceId)
    return result
  }

  static func syncReadLists(
    libraryIds: [String]?,
    page: Int,
    size: Int,
    sort: String?,
    search: String?,
    syncAutomaticBooks: Bool = true
  ) async throws -> Page<ReadList> {
    let session = InstanceSession.current
    let database = try await DatabaseOperator.database()
    let result = try await ReadListService.getReadLists(
      libraryIds: libraryIds,
      page: page,
      size: size,
      sort: sort,
      search: search,
      session: session
    )
    try session.requireActive()
    let automaticPolicyReadListIds = await database.upsertReadLists(
      result.content, instanceId: session.instanceId)
    if syncAutomaticBooks {
      await syncAutomaticReadListBooks(automaticPolicyReadListIds, session: session)
    }
    return result
  }

  static func syncReadList(id: String, session: InstanceSession = .current) async throws -> ReadList {
    let database = try await DatabaseOperator.database()
    let instanceId = session.instanceId
    do {
      let readList = try await ReadListService.getReadList(id: id, session: session)
      try session.requireActive()
      await database.upsertReadList(dto: readList, instanceId: instanceId)
      await postSidebarProjectionDidChange(instanceId: instanceId)
      let item = try? await database.fetchReadListDisplayItem(readListId: id, instanceId: instanceId)
      if item?.offlinePolicy != .manual {
        try? await syncAllReadListBooks(readListId: id, session: session)
      }
      return readList
    } catch APIError.notFound {
      try await confirmNotFound(session: session)
      await database.deleteReadList(id: id, instanceId: instanceId)
      await ContentProjectionNotifier.postReadListDidChange(readListId: id, refreshDelay: 0)
      await postSidebarProjectionDidChange(instanceId: instanceId)
      throw APIError.notFound(message: "Read list not found", url: nil, response: nil, request: nil)
    }
  }

  static func syncReadListBooks(
    readListId: String,
    page: Int,
    size: Int,
    browseOpts: ReadListBookBrowseOptions,
    libraryIds: [String]?,
    ordered: Bool = true
  ) async throws -> Page<Book> {
    let session = InstanceSession.current
    let database = try await DatabaseOperator.database()
    let result = try await ReadListService.getReadListBooks(
      readListId: readListId,
      page: page,
      size: size,
      browseOpts: browseOpts,
      libraryIds: libraryIds,
      ordered: ordered,
      session: session
    )
    try session.requireActive()
    await database.upsertBooks(result.content, instanceId: session.instanceId)
    return result
  }

  static func syncSmartListBooks(
    smartListId: String,
    page: Int,
    size: Int,
    search: BookSearch,
    sort: [String]?
  ) async throws -> Page<Book> {
    let session = InstanceSession.current
    let database = try await DatabaseOperator.database()
    let result = try await SmartListService.getSmartListBooks(
      smartListId: smartListId,
      search: search,
      page: page,
      size: size,
      sort: sort,
      session: session
    )
    try session.requireActive()
    await database.upsertBooks(result.content, instanceId: session.instanceId)
    return result
  }

  static func syncSmartListSeries(
    smartListId: String,
    page: Int,
    size: Int,
    search: SeriesSearch,
    sort: [String]?
  ) async throws -> Page<Series> {
    let session = InstanceSession.current
    let database = try await DatabaseOperator.database()
    let result = try await SmartListService.getSmartListSeries(
      smartListId: smartListId,
      search: search,
      page: page,
      size: size,
      sort: sort,
      session: session
    )
    try session.requireActive()
    await database.upsertSeriesList(result.content, instanceId: session.instanceId)
    return result
  }

  static func syncBookReadLists(bookId: String) async {
    do {
      let database = try await DatabaseOperator.database()
      let session = InstanceSession.current
      let readLists = try await BookService.getReadListsForBook(bookId: bookId, session: session)
      try session.requireActive()
      let instanceId = session.instanceId
      await database.upsertReadLists(readLists, instanceId: instanceId)
      // Update the book's cached readListIds
      let readListIds = readLists.map { $0.id }
      await database.updateBookReadListIds(
        bookId: bookId, readListIds: readListIds, instanceId: instanceId)
    } catch {
      logger.error("❌ Failed to sync book read lists: \(error)")
    }
  }

  static func syncAutomaticReadListBooks(
    _ readListIds: [String],
    session: InstanceSession = .current
  ) async {
    for readListId in Set(readListIds).sorted() {
      do {
        try await syncAllReadListBooks(readListId: readListId, session: session)
      } catch is CancellationError {
        return
      } catch {
        logger.error("❌ Failed to sync automatic read-list books \(readListId): \(error)")
      }
    }
  }

  static func syncDashboard(instanceId: String) async {
    guard let database = await DatabaseOperator.databaseIfConfigured() else {
      logger.warning("⚠️ Failed to get database operator for dashboard sync")
      return
    }

    let libraryIds = await database.fetchLibraries(instanceId: instanceId).map(\.id)
    _ = try? await syncBooksOnDeck(libraryIds: libraryIds, page: 0, size: 20)
    _ = try? await syncRecentlyAddedBooks(libraryIds: libraryIds, page: 0, size: 20)
    _ = try? await syncRecentlyReadBooks(libraryIds: libraryIds, page: 0, size: 20)
    _ = try? await syncRecentlyReleasedBooks(libraryIds: libraryIds, page: 0, size: 20)
    _ = try? await syncNewSeries(libraryIds: libraryIds, page: 0, size: 20)
    _ = try? await syncUpdatedSeries(libraryIds: libraryIds, page: 0, size: 20)
  }

  // MARK: - Cleanup

  static func clearInstanceData(instanceId: String) async {
    do {
      let database = try await DatabaseOperator.database()
      await database.clearInstanceData(instanceId: instanceId)
    } catch {
      logger.error("❌ Failed to clear instance data: \(error)")
    }
  }
}
