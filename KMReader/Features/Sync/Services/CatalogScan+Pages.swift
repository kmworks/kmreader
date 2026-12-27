nonisolated extension CatalogScan {
  func syncBooks(
    seriesId: String,
    page: Int,
    size: Int,
    browseOpts: BookBrowseOptions? = nil
  ) async throws -> Page<Book> {
    try await books {
      try await BookService.getBooks(
        seriesId: seriesId,
        page: page,
        size: size,
        browseOpts: browseOpts ?? BookBrowseOptions(),
        session: snapshot.session
      )
    }
  }

  func syncBrowseBooks(
    libraryIds: [String]?,
    page: Int,
    size: Int,
    searchTerm: String?,
    browseOpts: BookBrowseOptions
  ) async throws -> Page<Book> {
    try await books {
      try await BookService.getBrowseBooks(
        libraryIds: libraryIds,
        page: page,
        size: size,
        browseOpts: browseOpts,
        searchTerm: searchTerm,
        session: snapshot.session
      )
    }
  }

  func syncReadListBooks(
    readListId: String,
    page: Int,
    size: Int,
    browseOpts: ReadListBookBrowseOptions,
    libraryIds: [String]?,
    ordered: Bool = true
  ) async throws -> Page<Book> {
    try await books {
      try await ReadListService.getReadListBooks(
        readListId: readListId,
        page: page,
        size: size,
        browseOpts: browseOpts,
        libraryIds: libraryIds,
        ordered: ordered,
        session: snapshot.session
      )
    }
  }

  func syncSmartListBooks(
    smartListId: String,
    page: Int,
    size: Int,
    search: BookSearch,
    sort: [String]?
  ) async throws -> Page<Book> {
    try await books {
      try await SmartListService.getSmartListBooks(
        smartListId: smartListId,
        search: search,
        page: page,
        size: size,
        sort: sort,
        session: snapshot.session
      )
    }
  }

  func syncSeriesPage(
    libraryIds: [String]?,
    page: Int,
    size: Int,
    searchTerm: String?,
    browseOpts: SeriesBrowseOptions?
  ) async throws -> Page<Series> {
    try await series {
      try await SeriesService.getSeries(
        libraryIds: libraryIds,
        page: page,
        size: size,
        browseOpts: browseOpts ?? SeriesBrowseOptions(),
        searchTerm: searchTerm,
        session: snapshot.session
      )
    }
  }

  func syncCollectionSeries(
    collectionId: String,
    page: Int,
    size: Int,
    browseOpts: CollectionSeriesBrowseOptions,
    libraryIds: [String]?,
    ordered: Bool = true
  ) async throws -> Page<Series> {
    try await series {
      try await CollectionService.getCollectionSeries(
        collectionId: collectionId,
        page: page,
        size: size,
        browseOpts: browseOpts,
        libraryIds: libraryIds,
        ordered: ordered,
        session: snapshot.session
      )
    }
  }

  func syncSmartListSeries(
    smartListId: String,
    page: Int,
    size: Int,
    search: SeriesSearch,
    sort: [String]?
  ) async throws -> Page<Series> {
    try await series {
      try await SmartListService.getSmartListSeries(
        smartListId: smartListId,
        search: search,
        page: page,
        size: size,
        sort: sort,
        session: snapshot.session
      )
    }
  }

}
