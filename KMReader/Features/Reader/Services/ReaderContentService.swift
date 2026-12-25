//
// ReaderContentService.swift
//
//

import Foundation

@MainActor
struct ReaderContentService {
  private let logger = AppLogger(.reader)
  /// The login this reader flow belongs to. Requests resolve the current session for
  /// that same login each time, so a refused server switch that keeps this reader open
  /// keeps working after rollback, while switching servers or replacing the server's
  /// credentials with another account still refuses its requests.
  private let boundInstanceId = AppConfig.current.instanceId
  private let boundAuthMethod = AppConfig.current.authMethod
  private let boundAuthToken = AppConfig.current.authToken

  private var instanceId: String { boundInstanceId }

  private var activeSession: InstanceSession? {
    let current = APIClient.shared.session
    guard !boundInstanceId.isEmpty,
      current.instanceId == boundInstanceId,
      current.route.authMethod == boundAuthMethod,
      current.route.authToken == boundAuthToken,
      current.isActive
    else { return nil }
    return current
  }

  private func requireSession() throws -> InstanceSession {
    guard let activeSession else { throw CancellationError() }
    return activeSession
  }

  private var isLocalOnlyContent: Bool {
    !AppConfig.capabilities.canSync
  }

  func resolveBook(
    bookId: String,
    currentBook: () -> Book?,
    fallbackBook: Book
  ) async -> Book? {
    var resolvedBook: Book?
    let database = await DatabaseOperator.databaseIfConfigured()
    if let currentBook = currentBook(), currentBook.id == bookId {
      resolvedBook = currentBook
    } else if let cachedBook = await database?.fetchBook(id: bookId, instanceId: instanceId) {
      resolvedBook = cachedBook
    } else if fallbackBook.id == bookId {
      resolvedBook = fallbackBook
    }

    if !isLocalOnlyContent, let session = activeSession {
      if let syncedBook = try? await SyncService.syncBook(bookId: bookId, session: session) {
        resolvedBook = syncedBook
      }
    }
    return resolvedBook
  }

  func refreshManifestIfNeeded(for book: Book) async {
    let isBookDownloaded = await OfflineManager.shared.isBookDownloaded(bookId: book.id)

    // Refresh Divina manifest only when online and the book is not downloaded offline.
    if !isLocalOnlyContent, !isBookDownloaded {
      do {
        let manifest = try await BookService.getBookManifest(id: book.id, session: requireSession())
        let toc = await ReaderManifestService(bookId: book.id).parseTOC(manifest: manifest)
        let database = await DatabaseOperator.databaseIfConfigured()
        await database?.updateBookTOC(bookId: book.id, instanceId: instanceId, toc: toc)
      } catch {
        // Silently fail - we'll use cached manifest
      }
    }
  }

  func loadSeries(for book: Book) async -> Series? {
    let database = await DatabaseOperator.databaseIfConfigured()
    var series = await database?.fetchSeries(id: book.seriesId)
    if series == nil, !isLocalOnlyContent, let session = activeSession {
      series = try? await SyncService.syncSeriesDetail(seriesId: book.seriesId, session: session)
    }
    return series
  }

  func loadPages(for book: Book) async throws -> [BookPage] {
    let database = await DatabaseOperator.databaseIfConfigured()
    let storedPages: [BookPage]
    let shouldRefreshCachedPages: Bool
    if let localPages = await database?.fetchPages(id: book.id) {
      storedPages = localPages
      shouldRefreshCachedPages =
        !AppConfig.capabilities.shouldDownloadBeforeReading(
          preferOfflineFirst: AppConfig.offlineFirstReading, kind: book.downloadInfo.kind)
        && !isLocalOnlyContent
    } else if !isLocalOnlyContent {
      storedPages = try await BookService.getBookPages(id: book.id, session: requireSession())
      await database?.updateBookPages(bookId: book.id, instanceId: instanceId, pages: storedPages)
      shouldRefreshCachedPages = false
    } else {
      throw APIError.offline
    }
    return await resolvePages(
      for: book,
      pages: storedPages,
      shouldRefreshCachedPages: shouldRefreshCachedPages
    )
  }

  func fetchSegmentPages(
    for book: Book,
    shouldEnsureOfflineReady: Bool,
    ensureOfflineReady: () async throws -> Void
  ) async -> [BookPage]? {
    let database = await DatabaseOperator.databaseIfConfigured()
    let fetchedPages: [BookPage]
    let shouldRefreshCachedPages: Bool

    if shouldEnsureOfflineReady {
      do {
        try await ensureOfflineReady()
      } catch {
        logger.error("❌ Failed to prepare offline segment for book \(book.id): \(error)")
        return nil
      }

      guard let localPages = await database?.fetchPages(id: book.id) else {
        return nil
      }
      fetchedPages = localPages
      shouldRefreshCachedPages = false
    } else if let cachedPages = await database?.fetchPages(id: book.id) {
      fetchedPages = cachedPages
      shouldRefreshCachedPages = !isLocalOnlyContent
    } else {
      guard !isLocalOnlyContent else {
        return nil
      }

      do {
        fetchedPages = try await BookService.getBookPages(id: book.id, session: requireSession())
        await database?.updateBookPages(bookId: book.id, instanceId: instanceId, pages: fetchedPages)
        shouldRefreshCachedPages = false
      } catch {
        logger.error("❌ Failed to preload segment pages for book \(book.id): \(error)")
        return nil
      }
    }

    return await resolvePages(
      for: book,
      pages: fetchedPages,
      shouldRefreshCachedPages: shouldRefreshCachedPages
    )
  }

  private func resolvePages(
    for book: Book,
    pages: [BookPage],
    shouldRefreshCachedPages: Bool
  ) async -> [BookPage] {
    var resolvedPages = pages

    if shouldRefreshCachedPages,
      let refreshedPages = await refreshedCachedPages(resolvedPages, for: book)
    {
      resolvedPages = refreshedPages
    }

    if resolvedPages.contains(where: { !$0.hasValidDimensions }) {
      resolvedPages = await BookContentStore.shared.fillMissingPageDimensions(
        instanceId: instanceId,
        bookId: book.id,
        pages: resolvedPages
      )
    }

    return resolvedPages
  }

  /// The server's pages in place of cached ones that lack dimensions or no
  /// longer match the book, or nil when they need no refresh or it fails.
  private func refreshedCachedPages(_ pages: [BookPage], for book: Book) async -> [BookPage]? {
    let bookChanged = await !cachedPagesMatch(pages, book: book)
    guard bookChanged || pages.contains(where: { !$0.hasValidDimensions }) else { return nil }

    do {
      let serverPages = try await BookService.getBookPages(id: book.id, session: requireSession())
      let refreshedPages: [BookPage]
      if bookChanged {
        // A changed file can reuse a page's number and file name for another
        // image, so neither the cached sizes nor the cached images carry over.
        await CacheManager.clearCache(forBookId: book.id)
        refreshedPages = serverPages
      } else {
        refreshedPages = preservingKnownDimensions(in: serverPages, from: pages)
      }
      if let database = await DatabaseOperator.databaseIfConfigured() {
        await database.updateBookPages(bookId: book.id, instanceId: instanceId, pages: refreshedPages)
      }
      return refreshedPages
    } catch {
      logger.warning("⚠️ Failed to refresh pages from server for book \(book.id): \(error)")
      return nil
    }
  }

  /// Whether cached pages still describe the book the reader shows. The
  /// server serves page images by number from its latest analysis, so pages
  /// from an analysis with another page count no longer do. A downloaded
  /// book's pages describe its downloaded files, which the reader shows.
  private func cachedPagesMatch(_ pages: [BookPage], book: Book) async -> Bool {
    guard pages.count != book.media.pagesCount else { return true }
    return await OfflineManager.shared.isBookDownloaded(bookId: book.id)
  }

  private func preservingKnownDimensions(
    in refreshedPages: [BookPage],
    from cachedPages: [BookPage]
  ) -> [BookPage] {
    let cachedDimensionsByFileName = cachedPages.reduce(into: [String: (width: Int, height: Int)]()) {
      result, page in
      guard page.hasValidDimensions, let width = page.width, let height = page.height else { return }
      result[page.fileName] = (width, height)
    }

    return refreshedPages.map { page in
      guard !page.hasValidDimensions,
        let dimensions = cachedDimensionsByFileName[page.fileName]
      else {
        return page
      }
      return page.withDimensions(width: dimensions.width, height: dimensions.height)
    }
  }

  func loadSoloPages(for bookId: String) async -> [Int] {
    let database = await DatabaseOperator.databaseIfConfigured()
    return await database?.fetchSoloPages(id: bookId) ?? []
  }

  func loadTableOfContents(for book: Book) async -> [ReaderTOCEntry] {
    let mediaProfile = book.media.mediaProfileValue ?? .unknown
    let database = await DatabaseOperator.databaseIfConfigured()

    if mediaProfile == .epub {
      if let localTOC = await database?.fetchTOC(id: book.id) {
        return localTOC
      }
      if !isLocalOnlyContent {
        do {
          let manifest = try await BookService.getBookManifest(id: book.id, session: requireSession())
          let toc = await ReaderManifestService(bookId: book.id).parseTOC(manifest: manifest)
          await database?.updateBookTOC(bookId: book.id, instanceId: instanceId, toc: toc)
          return toc
        } catch {
          logger.error("❌ Failed to load TOC from manifest for book \(book.id): \(error)")
          return []
        }
      }
      return []
    }

    if mediaProfile == .pdf {
      return await database?.fetchTOC(id: book.id) ?? []
    }

    return []
  }

  func loadBookNavigation(for book: Book, readListId: String?) async -> [Book] {
    let database = await DatabaseOperator.databaseIfConfigured()
    let cachedBooks =
      await database?.fetchBookNavigationBooks(
        bookId: book.id,
        readListId: readListId,
        instanceId: instanceId
      ) ?? []

    if isLocalOnlyContent {
      return cachedBooks.contains(where: { $0.id == book.id }) ? cachedBooks : [book]
    }

    do {
      let session = try requireSession()
      if let readListId {
        try await SyncService.syncAllReadListBooks(readListId: readListId, session: session)
      } else {
        try await SyncService.syncAllSeriesBooks(seriesId: book.seriesId, session: session)
      }
    } catch is CancellationError {
      return cachedBooks.contains(where: { $0.id == book.id }) ? cachedBooks : [book]
    } catch {
      logger.warning("⚠️ Failed to refresh book navigation for \(book.id): \(error)")
    }

    let refreshedBooks =
      await database?.fetchBookNavigationBooks(
        bookId: book.id,
        readListId: readListId,
        instanceId: instanceId
      ) ?? []
    if refreshedBooks.contains(where: { $0.id == book.id }) {
      return refreshedBooks
    }
    return cachedBooks.contains(where: { $0.id == book.id }) ? cachedBooks : [book]
  }

  func resolveAdjacentBooks(for bookId: String, readListId: String?) async -> (
    previous: Book?, next: Book?
  ) {
    let database = await DatabaseOperator.databaseIfConfigured()

    let resolvedNextBook = await resolveAdjacentBook(
      direction: .next,
      bookId: bookId,
      readListId: readListId,
      instanceId: instanceId,
      database: database
    )
    guard activeSession != nil else { return (nil, nil) }
    let resolvedPreviousBook = await resolveAdjacentBook(
      direction: .previous,
      bookId: bookId,
      readListId: readListId,
      instanceId: instanceId,
      database: database
    )

    return (resolvedPreviousBook, resolvedNextBook)
  }

  private enum AdjacentBookDirection {
    case previous
    case next
  }

  private func resolveAdjacentBook(
    direction: AdjacentBookDirection,
    bookId: String,
    readListId: String?,
    instanceId: String,
    database: DatabaseOperator?
  ) async -> Book? {
    if isLocalOnlyContent {
      return await cachedAdjacentBook(
        direction: direction,
        bookId: bookId,
        readListId: readListId,
        instanceId: instanceId,
        database: database
      )
    }

    do {
      let session = try requireSession()
      let resolvedBook: Book?
      switch direction {
      case .previous:
        resolvedBook = try await BookService.getPreviousBook(
          bookId: bookId,
          readListId: readListId,
          session: session
        )
      case .next:
        resolvedBook = try await BookService.getNextBook(
          bookId: bookId,
          readListId: readListId,
          session: session
        )
      }

      guard session.isActive else { return nil }
      if let resolvedBook, let database {
        await database.upsertBook(dto: resolvedBook, instanceId: instanceId)
      }
      return resolvedBook
    } catch is CancellationError {
      return nil
    } catch {
      logger.warning(
        "⚠️ Failed to resolve \(direction == .next ? "next" : "previous") book from server for \(bookId): \(error)"
      )
      return await cachedAdjacentBook(
        direction: direction,
        bookId: bookId,
        readListId: readListId,
        instanceId: instanceId,
        database: database
      )
    }
  }

  private func cachedAdjacentBook(
    direction: AdjacentBookDirection,
    bookId: String,
    readListId: String?,
    instanceId: String,
    database: DatabaseOperator?
  ) async -> Book? {
    switch direction {
    case .previous:
      return await database?.getPreviousBook(
        instanceId: instanceId,
        bookId: bookId,
        readListId: readListId
      )
    case .next:
      return await database?.getNextBook(
        instanceId: instanceId,
        bookId: bookId,
        readListId: readListId,
        skipRead: ServerProfileService.skipsReadOnNext(instanceId: instanceId)
      )
    }
  }
}
