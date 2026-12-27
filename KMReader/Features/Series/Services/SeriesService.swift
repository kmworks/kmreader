//
// SeriesService.swift
//
//

import Foundation

nonisolated enum SeriesService {
  private static let apiClient = APIClient.shared

  static func getSeries(
    libraryIds: [String]? = nil,
    page: Int = 0,
    size: Int = 20,
    browseOpts: SeriesBrowseOptions,
    searchTerm: String? = nil,
    session: InstanceSession = .current
  ) async throws -> Page<Series> {
    let sort = searchTerm?.isEmpty == false ? nil : browseOpts.sortString
    var filters = browseOpts.toSearchFilters()
    filters.libraryIds = libraryIds
    let condition = SeriesSearch.buildCondition(filters: filters)

    let search = SeriesSearch(
      condition: condition,
      fullTextSearch: searchTerm?.isEmpty == false ? searchTerm : nil
    )

    return try await getSeriesList(
      search: search,
      page: page,
      size: size,
      sort: sort,
      session: session
    )
  }

  static func getSeriesList(
    search: SeriesSearch,
    page: Int = 0,
    size: Int = 20,
    sort: String? = nil,
    unpaged: Bool = false,
    session: InstanceSession = .current
  ) async throws -> Page<Series> {
    var queryItems: [URLQueryItem] = []

    if unpaged {
      queryItems.append(URLQueryItem(name: "unpaged", value: "true"))
    } else {
      queryItems.append(URLQueryItem(name: "page", value: "\(page)"))
      queryItems.append(URLQueryItem(name: "size", value: "\(size)"))
    }

    if let sort = sort {
      queryItems.append(URLQueryItem(name: "sort", value: sort))
    }

    let encoder = JSONEncoder()
    let jsonData = try encoder.encode(search)

    return try await apiClient.request(
      path: "/api/v1/series/list",
      method: "POST",
      body: jsonData,
      queryItems: queryItems,
      session: session
    )
  }

  static func getOneSeries(id: String, session: InstanceSession = .current) async throws -> Series {
    return try await apiClient.request(path: "/api/v1/series/\(id)", session: session)
  }

  static func getSeriesCollections(
    seriesId: String, session: InstanceSession = .current
  ) async throws -> [SeriesCollection] {
    return try await apiClient.request(path: "/api/v1/series/\(seriesId)/collections", session: session)
  }

  static func getNewSeries(
    libraryIds: [String]? = nil,
    page: Int = 0,
    size: Int = 20,
    session: InstanceSession = .current
  ) async throws -> Page<Series> {
    var queryItems = [
      URLQueryItem(name: "page", value: "\(page)"),
      URLQueryItem(name: "size", value: "\(size)"),
      URLQueryItem(name: "oneshot", value: "false"),
    ]

    // Support multiple libraryIds
    if let libraryIds = libraryIds, !libraryIds.isEmpty {
      for id in libraryIds where !id.isEmpty {
        queryItems.append(URLQueryItem(name: "library_id", value: id))
      }
    }

    return try await apiClient.request(path: "/api/v1/series/new", queryItems: queryItems, session: session)
  }

  static func getUpdatedSeries(
    libraryIds: [String]? = nil,
    page: Int = 0,
    size: Int = 20,
    session: InstanceSession = .current
  ) async throws -> Page<Series> {
    var queryItems = [
      URLQueryItem(name: "page", value: "\(page)"),
      URLQueryItem(name: "size", value: "\(size)"),
      URLQueryItem(name: "oneshot", value: "false"),
    ]

    // Support multiple libraryIds
    if let libraryIds = libraryIds, !libraryIds.isEmpty {
      for id in libraryIds where !id.isEmpty {
        queryItems.append(URLQueryItem(name: "library_id", value: id))
      }
    }

    return try await apiClient.request(
      path: "/api/v1/series/updated", queryItems: queryItems, session: session)
  }

  /// Get thumbnail URL for a series
  static func getSeriesThumbnailURL(id: String) -> URL? {
    let baseURL = AppConfig.current.serverURL
    guard !baseURL.isEmpty else { return nil }
    return URL(string: baseURL + "/api/v1/series/\(id)/thumbnail")
  }

  static func markAsRead(seriesId: String, session: InstanceSession = .current) async throws {
    let members = try await readStatusMembers(seriesIds: [seriesId], session: session)
    try await setReadStatus(
      seriesId: seriesId, completed: true, bookIds: members[seriesId] ?? [], session: session)
  }

  static func markAsUnread(seriesId: String, session: InstanceSession = .current) async throws {
    let members = try await readStatusMembers(seriesIds: [seriesId], session: session)
    try await setReadStatus(
      seriesId: seriesId, completed: false, bookIds: members[seriesId] ?? [], session: session)
  }

  static func setReadStatus(
    seriesId: String, completed: Bool, bookIds: Set<String>, session: InstanceSession
  ) async throws {
    try await ProgressSyncService.shared.setReadStatus(
      .series(seriesId, bookIds: bookIds), completed: completed, session: session
    ) {
      let _: EmptyResponse = try await apiClient.request(
        path: "/api/v1/series/\(seriesId)/read-progress",
        method: completed ? "POST" : "DELETE",
        session: session
      )
    }
  }

  /// Resolve the entire selection together. An evicted or moved book can still have queued progress.
  static func readStatusMembers(
    seriesIds: [String], session: InstanceSession
  ) async throws -> [String: Set<String>] {
    guard !seriesIds.isEmpty else { return [:] }
    var matches: [String: Set<String>] = [:]
    let selection = Set(seriesIds)
    var seen = Set<String>()
    let conditions = selection.sorted().map { ["seriesId": ["operator": "is", "value": $0]] }
    let search = BookSearch(condition: ["anyOf": conditions])
    var page = 0
    while true {
      try Task.checkCancellation()
      let result = try await BookService.getBooksList(
        search: search, page: page, size: 1000, session: session)
      guard result.number == page, result.last || !result.content.isEmpty else { throw URLError(.badServerResponse) }
      for book in result.content {
        guard selection.contains(book.seriesId), seen.insert(book.id).inserted else {
          throw URLError(.badServerResponse)
        }
        matches[book.seriesId, default: []].insert(book.id)
      }
      if result.last {
        guard seen.count == result.totalElements else { throw URLError(.badServerResponse) }
        return matches
      }
      page += 1
    }
  }

  static func analyzeSeries(seriesId: String) async throws {
    let _: EmptyResponse = try await apiClient.request(
      path: "/api/v1/series/\(seriesId)/analyze",
      method: "POST"
    )
  }

  static func refreshMetadata(seriesId: String) async throws {
    let _: EmptyResponse = try await apiClient.request(
      path: "/api/v1/series/\(seriesId)/metadata/refresh",
      method: "POST"
    )
  }

  static func deleteSeries(seriesId: String, session: InstanceSession = .current) async throws {
    let _: EmptyResponse = try await apiClient.request(
      path: "/api/v1/series/\(seriesId)/file",
      method: "DELETE",
      session: session
    )
  }

  static func updateSeriesMetadata(
    seriesId: String, metadata: [String: Any], session: InstanceSession = .current
  ) async throws {
    let jsonData = try JSONSerialization.data(withJSONObject: metadata, options: [.sortedKeys])
    let _: EmptyResponse = try await apiClient.request(
      path: "/api/v1/series/\(seriesId)/metadata",
      method: "PATCH",
      body: jsonData,
      session: session
    )
  }
}
