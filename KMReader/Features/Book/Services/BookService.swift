//
// BookService.swift
//
//

import Foundation

nonisolated struct BookFileDownloadResult: Sendable {
  let contentType: String?
  let suggestedFilename: String?
}

nonisolated enum BookService {
  private static let apiClient = APIClient.shared
  private static let logger = AppLogger(.api)

  static func getBooks(
    seriesId: String,
    page: Int = 0,
    size: Int = 500,
    browseOpts: BookBrowseOptions,
    libraryIds: [String]? = nil,
    session: InstanceSession = .current
  ) async throws -> Page<Book> {
    let sort = browseOpts.sortQueryValues
    var filters = browseOpts.toSearchFilters()
    filters.libraryIds = libraryIds
    filters.seriesId = seriesId
    let condition = BookSearch.buildCondition(filters: filters)
    let search = BookSearch(condition: condition)

    return try await getBooksList(
      search: search,
      page: page,
      size: size,
      sort: sort,
      session: session
    )
  }

  static func getBook(id: String, session: InstanceSession = .current) async throws -> Book {
    return try await apiClient.request(path: "/api/v1/books/\(id)", session: session)
  }

  static func getReadListsForBook(
    bookId: String, session: InstanceSession = .current
  ) async throws -> [ReadList] {
    return try await apiClient.request(path: "/api/v1/books/\(bookId)/readlists", session: session)
  }

  static func getBookPages(
    id: String, session: InstanceSession = .current
  ) async throws -> [BookPage] {
    return try await apiClient.request(path: "/api/v1/books/\(id)/pages", session: session)
  }

  static func getBookManifest(
    id: String, session: InstanceSession = .current
  ) async throws -> DivinaManifest {
    return try await apiClient.request(
      path: "/api/v1/books/\(id)/manifest",
      headers: ["Accept": "application/divina+json"],
      session: session
    )
  }

  static func getBookWebPubManifest(bookId: String, session: InstanceSession = .current) async throws
    -> WebPubPublication
  {
    return try await apiClient.request(
      path: "/api/v1/books/\(bookId)/manifest",
      headers: ["Accept": "application/webpub+json"], session: session
    )
  }

  static func fetchRemoteWebPubProgression(
    bookId: String, session: InstanceSession = .current
  ) async -> RemoteEpubProgressionFetchResult {
    let requestPath = "/api/v1/books/\(bookId)/progression"

    do {
      let response = try await apiClient.requestData(
        path: requestPath,
        headers: ["Accept": "application/vnd.readium.progression+json"],
        session: session
      )
      return decodeRemoteWebPubProgression(bookId: bookId, path: requestPath, data: response.data)
    } catch let apiError as APIError {
      if apiError.statusCode == 404 {
        logger.debug("⏭️ [Progress/Epub] Remote progression missing (404): book=\(bookId)")
        return .missing
      }

      if isRetryableProgressionError(apiError) {
        return .retryableFailure(apiError)
      }

      logger.warning(
        "⏭️ [Progress/Epub] Non-retryable remote progression response: book=\(bookId), status=\(apiError.statusCode ?? -1)"
      )
      return .invalidPayload(apiError)
    } catch {
      return .retryableFailure(error)
    }
  }

  static func getWebPubProgression(
    bookId: String, session: InstanceSession = .current
  ) async throws -> R2Progression? {
    switch await fetchRemoteWebPubProgression(bookId: bookId, session: session) {
    case .available(let progression):
      return progression
    case .missing:
      return nil
    case .retryableFailure(let error), .invalidPayload(let error):
      throw error
    }
  }

  static func getWebPubPositions(bookId: String, session: InstanceSession) async throws -> R2Positions? {
    do {
      return try await apiClient.request(path: "/api/v1/books/\(bookId)/positions", session: session)
    } catch let error as APIError where !isRetryableProgressionError(error) {
      logger.warning("No usable WebPub positions for book \(bookId): \(error)")
      return nil
    }
  }

  private static func decodeRemoteWebPubProgression(
    bookId: String,
    path: String,
    data: Data
  ) -> RemoteEpubProgressionFetchResult {
    guard !data.isEmpty else {
      logger.debug("⏭️ [Progress/Epub] Remote progression missing (empty body): book=\(bookId)")
      return .missing
    }

    do {
      let progression = try R2ProgressionCodec.makeDecoder().decode(R2Progression.self, from: data)
      if isEmptyProgressionLocator(progression.locator) {
        logger.debug("⏭️ [Progress/Epub] Remote progression missing (empty locator): book=\(bookId)")
        return .missing
      }
      return .available(progression)
    } catch {
      if hasEmptyProgressionLocatorPayload(data) {
        logger.debug("⏭️ [Progress/Epub] Remote progression missing (empty raw locator): book=\(bookId)")
        return .missing
      }

      let responseBody = String(data: data, encoding: .utf8)
      return .invalidPayload(
        APIError.decodingError(
          error,
          url: AppConfig.current.serverURL + path,
          response: responseBody
        )
      )
    }
  }

  private static func isEmptyProgressionLocator(_ locator: R2Locator) -> Bool {
    locator.href.isEmpty
      && locator.type.isEmpty
      && locator.title == nil
      && locator.locations == nil
      && locator.text == nil
      && locator.koboSpan == nil
  }

  private static func hasEmptyProgressionLocatorPayload(_ data: Data) -> Bool {
    guard
      let jsonObject = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
      let locator = jsonObject["locator"] as? [String: Any]
    else {
      return false
    }

    return locator.isEmpty
  }

  private static func isRetryableProgressionError(_ error: APIError) -> Bool {
    if let status = error.statusCode { return [401, 408, 429].contains(status) || (500...599).contains(status) }
    switch error {
    case .networkError, .offline, .noServer, .invalidResponse:
      return true
    default:
      return false
    }
  }

  static func updateWebPubProgression(
    bookId: String,
    progression: R2Progression,
    session: InstanceSession = .current
  ) async throws {
    logger.debug(
      "📡 [Progress/Epub] Request start: book=\(bookId), href=\(progression.locator.href), progression=\(progression.locator.locations?.progression ?? 0), totalProgression=\(progression.locator.locations?.totalProgression ?? 0)"
    )
    let data = try R2ProgressionCodec.makeEncoder().encode(progression)
    let _: EmptyResponse = try await apiClient.request(
      path: "/api/v1/books/\(bookId)/progression",
      method: "PUT",
      body: data,
      maxRetryCount: 0,
      session: session
    )
    logger.debug("✅ [Progress/Epub] Request completed: book=\(bookId)")
  }

  static func downloadBookFile(
    bookId: String, to destinationURL: URL, session: InstanceSession? = nil
  ) async throws -> BookFileDownloadResult {
    let result = try await apiClient.requestFileWithProgress(
      path: "/api/v1/books/\(bookId)/file",
      progressKey: bookId,
      destinationURL: destinationURL,
      session: session
    )
    return BookFileDownloadResult(
      contentType: result.contentType,
      suggestedFilename: result.suggestedFilename
    )
  }

  static func getBrowseBooks(
    libraryIds: [String]? = nil,
    page: Int = 0,
    size: Int = 20,
    browseOpts: BookBrowseOptions,
    searchTerm: String? = nil,
    session: InstanceSession = .current
  ) async throws -> Page<Book> {
    let sort = searchTerm?.isEmpty == false ? nil : browseOpts.sortQueryValues
    var filters = browseOpts.toSearchFilters()
    filters.libraryIds = libraryIds
    let condition = BookSearch.buildCondition(filters: filters)
    let search = BookSearch(
      condition: condition,
      fullTextSearch: searchTerm?.isEmpty == false ? searchTerm : nil
    )

    return try await getBooksList(
      search: search,
      page: page,
      size: size,
      sort: sort,
      session: session
    )
  }

  static func getBooksList(
    search: BookSearch,
    page: Int = 0,
    size: Int = 20,
    sort: [String]? = nil,
    unpaged: Bool = false,
    session: InstanceSession = .current
  ) async throws -> Page<Book> {
    var queryItems: [URLQueryItem] = []

    if unpaged {
      queryItems.append(URLQueryItem(name: "unpaged", value: "true"))
    } else {
      queryItems.append(URLQueryItem(name: "page", value: "\(page)"))
      queryItems.append(URLQueryItem(name: "size", value: "\(size)"))
    }

    for value in sort ?? [] {
      queryItems.append(URLQueryItem(name: "sort", value: value))
    }

    let encoder = JSONEncoder()
    let jsonData = try encoder.encode(search)

    return try await apiClient.request(
      path: "/api/v1/books/list",
      method: "POST",
      body: jsonData,
      queryItems: queryItems,
      session: session
    )
  }

  static func getBooksOnDeck(
    libraryIds: [String]? = nil,
    page: Int = 0,
    size: Int = 20,
    session: InstanceSession = .current
  ) async throws -> Page<Book> {
    var queryItems = [
      URLQueryItem(name: "page", value: "\(page)"),
      URLQueryItem(name: "size", value: "\(size)"),
    ]

    // Support multiple libraryIds
    if let libraryIds = libraryIds, !libraryIds.isEmpty {
      for id in libraryIds where !id.isEmpty {
        queryItems.append(URLQueryItem(name: "library_id", value: id))
      }
    }

    return try await apiClient.request(
      path: "/api/v1/books/ondeck", queryItems: queryItems, session: session)
  }

  /// Get thumbnail URL for a book
  static func getBookThumbnailURL(id: String) -> URL? {
    let baseURL = AppConfig.current.serverURL
    guard !baseURL.isEmpty else { return nil }
    return URL(string: baseURL + "/api/v1/books/\(id)/thumbnail")
  }

  /// Get page thumbnail URL for a book
  static func getBookPageThumbnailURL(bookId: String, page: Int) -> URL? {
    let baseURL = AppConfig.current.serverURL
    guard !baseURL.isEmpty else { return nil }
    return URL(string: baseURL + "/api/v1/books/\(bookId)/pages/\(page)/thumbnail")
  }

  /// Get direct page image URL for a book page
  static func getBookPageURL(bookId: String, page: Int) -> URL? {
    let baseURL = AppConfig.current.serverURL
    guard !baseURL.isEmpty else { return nil }
    return URL(string: baseURL + "/api/v1/books/\(bookId)/pages/\(page)")
  }

  static func getBookPage(
    bookId: String, page: Int, session: InstanceSession? = nil
  ) async throws -> (data: Data, contentType: String?) {
    let result = try await apiClient.requestData(path: "/api/v1/books/\(bookId)/pages/\(page)", session: session)
    return (data: result.data, contentType: result.contentType)
  }

  static func downloadResource(at url: URL) async throws -> (data: Data, contentType: String?) {
    let result = try await apiClient.requestData(url: url)
    return (data: result.data, contentType: result.contentType)
  }

  static func downloadImageResource(
    at url: URL,
    session: InstanceSession? = nil
  ) async throws -> (data: Data, contentType: String?) {
    let result = try await apiClient.requestData(
      url: url,
      headers: ["Accept": "image/*"],
      session: session
    )
    return (data: result.data, contentType: result.contentType)
  }

  static func updatePageReadProgress(
    bookId: String,
    page: Int,
    completed: Bool = false,
    session: InstanceSession = .current
  ) async throws {
    logger.debug(
      "📡 [Progress/Page] Request start: book=\(bookId), page=\(page), completed=\(completed)"
    )
    let body = ["page": page, "completed": completed] as [String: Any]
    let jsonData = try JSONSerialization.data(withJSONObject: body, options: [.sortedKeys])

    let _: EmptyResponse = try await apiClient.request(
      path: "/api/v1/books/\(bookId)/read-progress",
      method: "PATCH",
      body: jsonData,
      maxRetryCount: 0,
      session: session
    )
    logger.debug("✅ [Progress/Page] Request completed: book=\(bookId), page=\(page)")
  }

  static func deleteReadProgress(bookId: String) async throws {
    let _: EmptyResponse = try await apiClient.request(
      path: "/api/v1/books/\(bookId)/read-progress",
      method: "DELETE"
    )
  }

  static func getNextBook(
    bookId: String, readListId: String? = nil, session: InstanceSession = .current
  ) async throws -> Book? {
    do {
      if let readListId = readListId {
        // Use readlist-specific endpoint when readListId is provided
        return try await apiClient.request(
          path: "/api/v1/readlists/\(readListId)/books/\(bookId)/next",
          session: session
        )
      } else {
        // Use series endpoint when no readListId
        return try await apiClient.request(
          path: "/api/v1/books/\(bookId)/next",
          session: session
        )
      }
    } catch APIError.notFound {
      return nil
    }
  }

  static func getPreviousBook(
    bookId: String, readListId: String? = nil, session: InstanceSession = .current
  ) async throws -> Book? {
    do {
      if let readListId = readListId {
        return try await apiClient.request(
          path: "/api/v1/readlists/\(readListId)/books/\(bookId)/previous",
          session: session
        )
      } else {
        return try await apiClient.request(path: "/api/v1/books/\(bookId)/previous", session: session)
      }
    } catch APIError.notFound {
      return nil
    }
  }

  static func analyzeBook(bookId: String) async throws {
    let _: EmptyResponse = try await apiClient.request(
      path: "/api/v1/books/\(bookId)/analyze",
      method: "POST"
    )
  }

  static func refreshMetadata(bookId: String) async throws {
    let _: EmptyResponse = try await apiClient.request(
      path: "/api/v1/books/\(bookId)/metadata/refresh",
      method: "POST"
    )
  }

  static func deleteBook(bookId: String, session: InstanceSession = .current) async throws {
    let _: EmptyResponse = try await apiClient.request(
      path: "/api/v1/books/\(bookId)/file",
      method: "DELETE",
      session: session
    )
  }

  static func sendReadStatus(bookId: String, completed: Bool, session: InstanceSession) async throws {
    if completed {
      // Fetch the book to get the total page count
      let book = try await getBook(id: bookId, session: session)
      let lastPage = book.media.pagesCount

      // Use PATCH with completed: true and the last page number
      let body = ["page": lastPage, "completed": true] as [String: Any]
      let jsonData = try JSONSerialization.data(withJSONObject: body, options: [.sortedKeys])

      let _: EmptyResponse = try await apiClient.request(
        path: "/api/v1/books/\(bookId)/read-progress",
        method: "PATCH",
        body: jsonData,
        session: session
      )
    } else {
      let _: EmptyResponse = try await apiClient.request(
        path: "/api/v1/books/\(bookId)/read-progress",
        method: "DELETE",
        session: session
      )
    }
  }

  static func getRecentlyReadBooks(
    libraryIds: [String]? = nil,
    page: Int = 0,
    size: Int = 20,
    session: InstanceSession = .current
  ) async throws -> Page<Book> {
    // Get books with READ status, sorted by last read date
    let condition = BookSearch.buildCondition(
      filters: BookSearchFilters(
        libraryIds: libraryIds,
        includeReadStatuses: [.read]
      )
    )

    let search = BookSearch(condition: condition)

    return try await getBooksList(
      search: search,
      page: page,
      size: size,
      sort: ["readProgress.readDate,desc"],
      session: session
    )
  }

  static func getRecentlyAddedBooks(
    libraryIds: [String]? = nil,
    page: Int = 0,
    size: Int = 20,
    session: InstanceSession = .current
  ) async throws -> Page<Book> {
    // Get books sorted by created date (most recent first)
    // Empty condition means match all books
    let condition = BookSearch.buildCondition(
      filters: BookSearchFilters(libraryIds: libraryIds)
    )

    let search = BookSearch(condition: condition)

    return try await getBooksList(
      search: search,
      page: page,
      size: size,
      sort: ["createdDate,desc"],
      session: session
    )
  }

  static func getRecentlyReleasedBooks(
    libraryIds: [String]? = nil,
    page: Int = 0,
    size: Int = 20,
    session: InstanceSession = .current
  ) async throws -> Page<Book> {
    // Get books sorted by release date (most recent first)
    let condition = BookSearch.buildCondition(
      filters: BookSearchFilters(
        libraryIds: libraryIds,
        releaseDateAfter: recentlyReleasedCutoffDate()
      )
    )

    let search = BookSearch(condition: condition)

    return try await getBooksList(
      search: search,
      page: page,
      size: size,
      sort: ["metadata.releaseDate,desc"],
      session: session
    )
  }

  static func updateBookMetadata(
    bookId: String, metadata: [String: Any], session: InstanceSession = .current
  ) async throws {
    let jsonData = try JSONSerialization.data(withJSONObject: metadata, options: [.sortedKeys])
    let _: EmptyResponse = try await apiClient.request(
      path: "/api/v1/books/\(bookId)/metadata",
      method: "PATCH",
      body: jsonData,
      session: session
    )
  }

  private static func recentlyReleasedCutoffDate(referenceDate: Date = Date()) -> Date {
    Calendar.current.date(byAdding: .month, value: -1, to: referenceDate) ?? referenceDate
  }
}
