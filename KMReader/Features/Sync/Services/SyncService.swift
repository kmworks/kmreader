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
      try await CatalogSnapshot.read(session: session) { snapshot in
        var page = 0
        var hasMore = true
        let filters = SeriesSearchFilters(libraryIds: [libraryId])
        let condition = SeriesSearch.buildCondition(filters: filters)
        let search = SeriesSearch(condition: condition)
        while hasMore {
          let result = try await SeriesService.getSeriesList(
            search: search, page: page, size: syncPageSize, session: session)
          try await snapshot.apply(to: database, series: result.content)
          hasMore = !result.last
          page += 1
        }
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
    return try await CatalogSnapshot.series(session: session) {
      try await SeriesService.getSeries(
        libraryIds: libraryIds,
        page: page,
        size: size,
        browseOpts: browseOpts ?? SeriesBrowseOptions(),
        searchTerm: searchTerm,
        session: session
      )
    }
  }

  static func syncSeriesDetail(
    seriesId: String, session: InstanceSession = .current
  ) async throws -> Series {
    let database = try await DatabaseOperator.database()
    return try await CatalogSnapshot.read(session: session) { snapshot in
      let series = try await fetchSeriesDetail(seriesId: seriesId, database: database, session: session)
      try await snapshot.apply(to: database, series: [series])
      return series
    }
  }

  private static func fetchSeriesDetail(
    seriesId: String, database: DatabaseOperator, session: InstanceSession
  ) async throws -> Series {
    do {
      return try await SeriesService.getOneSeries(id: seriesId, session: session)
    } catch APIError.notFound {
      try session.requireActive()
      let instanceId = session.instanceId
      let item = try? await database.fetchSeriesDisplayItem(seriesId: seriesId, instanceId: instanceId)
      await database.deleteSeries(id: seriesId, instanceId: instanceId)
      await ContentProjectionNotifier.postSeriesDidChange(
        seriesId: seriesId,
        libraryId: item?.series.libraryId,
        refreshDelay: 0
      )
      throw APIError.notFound(message: "Series not found", url: nil, response: nil, request: nil)
    }
  }

  static func syncNewSeries(libraryIds: [String]?, page: Int, size: Int) async throws -> Page<Series> {
    let session = InstanceSession.current
    return try await CatalogSnapshot.series(session: session) {
      try await SeriesService.getNewSeries(
        libraryIds: libraryIds, page: page, size: size, session: session)
    }
  }

  static func syncUpdatedSeries(libraryIds: [String]?, page: Int, size: Int) async throws -> Page<Series> {
    let session = InstanceSession.current
    return try await CatalogSnapshot.series(session: session) {
      try await SeriesService.getUpdatedSeries(
        libraryIds: libraryIds, page: page, size: size, session: session)
    }
  }

  static func syncBooks(
    seriesId: String,
    page: Int,
    size: Int,
    browseOpts: BookBrowseOptions? = nil,
  ) async throws -> Page<Book> {
    let session = InstanceSession.current
    return try await CatalogSnapshot.books(session: session) {
      try await BookService.getBooks(
        seriesId: seriesId,
        page: page,
        size: size,
        browseOpts: browseOpts ?? BookBrowseOptions(),
        session: session
      )
    }
  }

  static func syncBooksList(
    search: BookSearch,
    page: Int,
    size: Int,
    sort: String?
  ) async throws -> Page<Book> {
    let session = InstanceSession.current
    return try await CatalogSnapshot.books(session: session) {
      try await BookService.getBooksList(
        search: search,
        page: page,
        size: size,
        sort: sort.map { [$0] },
        session: session
      )
    }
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
    return try await CatalogSnapshot.books(session: session) {
      try await BookService.getBrowseBooks(
        libraryIds: libraryIds,
        page: page,
        size: size,
        browseOpts: browseOpts,
        searchTerm: searchTerm,
        session: session
      )
    }
  }

  static func syncBooksOnDeck(libraryIds: [String]?, page: Int, size: Int) async throws -> Page<Book> {
    let session = InstanceSession.current
    return try await CatalogSnapshot.books(session: session) {
      try await BookService.getBooksOnDeck(
        libraryIds: libraryIds, page: page, size: size, session: session)
    }
  }

  static func syncRecentlyReadBooks(libraryIds: [String]?, page: Int, size: Int) async throws -> Page<Book> {
    let session = InstanceSession.current
    return try await CatalogSnapshot.books(session: session) {
      try await BookService.getRecentlyReadBooks(
        libraryIds: libraryIds, page: page, size: size, session: session)
    }
  }

  static func syncRecentlyAddedBooks(libraryIds: [String]?, page: Int, size: Int) async throws -> Page<
    Book
  > {
    let session = InstanceSession.current
    return try await CatalogSnapshot.books(session: session) {
      try await BookService.getRecentlyAddedBooks(
        libraryIds: libraryIds, page: page, size: size, session: session)
    }
  }

  static func syncRecentlyReleasedBooks(libraryIds: [String]?, page: Int, size: Int) async throws -> Page<
    Book
  > {
    let session = InstanceSession.current
    return try await CatalogSnapshot.books(session: session) {
      try await BookService.getRecentlyReleasedBooks(
        libraryIds: libraryIds, page: page, size: size, session: session)
    }
  }

  /// Sync all books for a series (all pages) - used before offline policy operations.
  /// Bound to `session`: leaving the server cancels the next page.
  static func syncAllSeriesBooks(
    seriesId: String, session: InstanceSession = .current
  ) async throws {
    let database = try await DatabaseOperator.database()
    try await CatalogSnapshot.read(session: session) { snapshot in
      var members: [String: ReadStatus] = [:]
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
        try await snapshot.apply(to: database, books: result.content)
        for book in result.content where !book.deleted {
          members[book.id] = book.readStatus
        }
        hasMore = !result.last
        page += 1
      }
      try await snapshot.finishSeries(seriesId, members: members, database: database)
    }
    logger.info("📚 Synced all books for series \(seriesId)")
  }

  /// Sync all series for a collection (all pages) - used before queueing its downloads.
  /// Bound to `session`: leaving the server cancels the next page.
  static func syncAllCollectionSeries(
    collectionId: String, session: InstanceSession = .current
  ) async throws {
    try await CatalogSnapshot.read(session: session) { snapshot in
      var page = 0
      var hasMore = true

      while hasMore {
        let result = try await CollectionService.getCollectionSeries(
          collectionId: collectionId,
          page: page,
          size: syncPageSize,
          browseOpts: CollectionSeriesBrowseOptions(),
          libraryIds: nil,
          session: session
        )
        try await snapshot.apply(to: DatabaseOperator.database(), series: result.content)
        hasMore = !result.last
        page += 1
      }
    }
    logger.info("📚 Synced all series for collection \(collectionId)")
  }

  /// Sync all books for a readlist (all pages) - used before offline policy operations.
  /// Bound to `session`: leaving the server cancels the next page.
  static func syncAllReadListBooks(
    readListId: String, session: InstanceSession = .current
  ) async throws {
    let database = try await DatabaseOperator.database()
    try await CatalogSnapshot.read(session: session) { snapshot in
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
        try await snapshot.apply(to: database, books: result.content)
        bookIds.append(contentsOf: result.content.map(\.id))
        hasMore = !result.last
        page += 1
      }
      try await database.replaceReadListBookIds(
        readListId: readListId, from: snapshot, bookIds: bookIds)
    }
    logger.info("📖 Synced all books for readlist \(readListId)")
  }

  static func syncBook(bookId: String, session: InstanceSession = .current) async throws -> Book {
    let database = try await DatabaseOperator.database()
    return try await CatalogSnapshot.read(session: session) { snapshot in
      let book = try await fetchBookDetail(bookId: bookId, database: database, session: session)
      try session.requireActive()
      let instanceId = session.instanceId
      try await snapshot.apply(to: database, books: [book])
      // The stored book can be ahead: progress waiting for upload survives the refresh.
      let stored = await database.fetchBook(id: bookId, instanceId: instanceId)
      try session.requireActive()
      return stored ?? book
    }
  }

  private static func fetchBookDetail(
    bookId: String, database: DatabaseOperator, session: InstanceSession
  ) async throws -> Book {
    do {
      return try await BookService.getBook(id: bookId, session: session)
    } catch APIError.notFound {
      try session.requireActive()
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
      throw APIError.notFound(message: "Book not found", url: nil, response: nil, request: nil)
    }
  }

  static func syncBookAndSeries(bookId: String, seriesId: String) async throws {
    let session = InstanceSession.current
    let database = try await DatabaseOperator.database()
    try await CatalogSnapshot.read(session: session) { snapshot in
      async let bookTask = BookService.getBook(id: bookId, session: session)
      async let seriesTask = SeriesService.getOneSeries(id: seriesId, session: session)

      let book = try await bookTask
      let series = try await seriesTask
      try await snapshot.apply(to: database, books: [book], series: [series])
    }
  }

  static func refreshSeriesProgress(_ ids: Set<String>, snapshot: CatalogSnapshot) async {
    do {
      let database = try await DatabaseOperator.database()
      let libraries = try await database.seriesForProgressRefresh(ids, from: snapshot)
      let seriesIds = libraries.keys.sorted()
      let batchSize = 100
      for start in stride(from: 0, to: seriesIds.count, by: batchSize) {
        try await database.validate(snapshot)
        let batch = seriesIds[start...].prefix(batchSize)
        let members = try await SeriesService.readingMembers(
          seriesIds: Set(batch), onlyStarted: true, session: snapshot.session)
        let changed = try await database.applySeriesProgress(members, from: snapshot)
        for id in changed {
          try snapshot.session.requireActive()
          await ContentProjectionNotifier.postSeriesDidChange(
            seriesId: id, libraryId: libraries[id], reason: .readingProgress)
        }
      }
    } catch is CancellationError {
      return
    } catch is CatalogSnapshot.Invalidated {
      return
    } catch {
      logger.error("Failed to refresh series progress: \(error)")
    }
  }

  /// Replay already owns the upload queue. Refresh all affected parents and
  /// children in a single catalog merge without starting another replay.
  static func refreshUploadedBooks(_ ids: Set<String>, session: InstanceSession) async {
    guard !ids.isEmpty, session.isActive else { return }
    do {
      let database = try await DatabaseOperator.database()
      try await CatalogSnapshot.read(session: session) { snapshot in
        var books: [Book] = []
        for id in ids {
          try Task.checkCancellation()
          try session.requireActive()
          if let book = try? await fetchBookDetail(bookId: id, database: database, session: session) {
            books.append(book)
          }
        }
        let series = await fetchVisited(Set(books.map(\.seriesId))) {
          try await fetchSeriesDetail(seriesId: $0, database: database, session: session)
        }
        try await snapshot.apply(to: database, books: books, series: series)
      }
    } catch is CancellationError {
      return
    } catch {
      logger.error("Failed to refresh uploaded books: \(error)")
    }
  }

  static func syncVisitedItems(
    bookIds: Set<String>,
    seriesIds: Set<String>,
    session: InstanceSession = .current
  ) async {
    guard !session.isLocal, session.isActive else { return }
    guard !bookIds.isEmpty || !seriesIds.isEmpty else { return }

    do {
      let database = try await DatabaseOperator.database()
      if try await database.recoverCompletedEpubProgress(instanceId: session.instanceId) {
        await ProgressSyncService.shared.syncPendingProgress(instanceId: session.instanceId, showsNotifications: false)
      }
      try await CatalogSnapshot.read(session: session) { snapshot in
        async let books = fetchVisited(bookIds) { try await BookService.getBook(id: $0, session: session) }
        async let series = fetchVisited(seriesIds) { try await SeriesService.getOneSeries(id: $0, session: session) }
        try await snapshot.apply(to: database, books: books, series: series)
      }
    } catch is CancellationError {
      return
    } catch {
      logger.error("Failed to refresh visited items: \(error)")
    }
  }

  private static func fetchVisited<Item: Sendable>(
    _ ids: Set<String>, fetch: @escaping @Sendable (String) async throws -> Item
  ) async -> [Item] {
    await withTaskGroup(of: Item?.self) { group in
      for id in ids {
        group.addTask { try? await fetch(id) }
      }
      var items: [Item] = []
      for await item in group {
        if let item { items.append(item) }
      }
      return items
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
      try session.requireActive()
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
    return try await CatalogSnapshot.series(session: session) {
      try await CollectionService.getCollectionSeries(
        collectionId: collectionId,
        page: page,
        size: size,
        browseOpts: browseOpts,
        libraryIds: libraryIds,
        ordered: ordered,
        session: session
      )
    }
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
      try session.requireActive()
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
    return try await CatalogSnapshot.books(session: session) {
      try await ReadListService.getReadListBooks(
        readListId: readListId,
        page: page,
        size: size,
        browseOpts: browseOpts,
        libraryIds: libraryIds,
        ordered: ordered,
        session: session
      )
    }
  }

  static func syncSmartListBooks(
    smartListId: String,
    page: Int,
    size: Int,
    search: BookSearch,
    sort: [String]?
  ) async throws -> Page<Book> {
    let session = InstanceSession.current
    return try await CatalogSnapshot.books(session: session) {
      try await SmartListService.getSmartListBooks(
        smartListId: smartListId,
        search: search,
        page: page,
        size: size,
        sort: sort,
        session: session
      )
    }
  }

  static func syncSmartListSeries(
    smartListId: String,
    page: Int,
    size: Int,
    search: SeriesSearch,
    sort: [String]?
  ) async throws -> Page<Series> {
    let session = InstanceSession.current
    return try await CatalogSnapshot.series(session: session) {
      try await SmartListService.getSmartListSeries(
        smartListId: smartListId,
        search: search,
        page: page,
        size: size,
        sort: sort,
        session: session
      )
    }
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
