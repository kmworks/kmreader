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

  static func sendReadStatus(seriesId: String, completed: Bool, session: InstanceSession) async throws {
    let _: EmptyResponse = try await apiClient.request(
      path: "/api/v1/series/\(seriesId)/read-progress",
      method: completed ? "POST" : "DELETE",
      session: session
    )
  }

  /// Resolve the entire selection together. An evicted or moved book can still have queued progress.
  static func readStatusMembers(
    seriesIds: [String], session: InstanceSession
  ) async throws -> [String: Set<String>] {
    let members = try await readingMembers(seriesIds: Set(seriesIds), onlyStarted: false, session: session)
    return members.mapValues { Set($0.keys) }
  }

  /// The same paginated membership query serves both manual selections and
  /// partial series projections. For counts, unread books are the remainder.
  static func readingMembers(
    seriesIds: Set<String>, onlyStarted: Bool, session: InstanceSession
  ) async throws -> [String: [String: ReadStatus]] {
    guard !seriesIds.isEmpty else { return [:] }
    var matches = Dictionary(uniqueKeysWithValues: seriesIds.map { ($0, [String: ReadStatus]()) })
    var seen = Set<String>()
    let conditions = seriesIds.sorted().map { ["seriesId": ["operator": "is", "value": $0]] }
    var condition: [String: Any] = ["anyOf": conditions]
    if onlyStarted {
      condition = [
        "allOf": [
          condition,
          ["deleted": ["operator": "isFalse"]],
          ["readStatus": ["operator": "isNot", "value": ReadStatus.unread.rawValue]],
        ]
      ]
    }
    let search = BookSearch(condition: condition)
    var page = 0
    while true {
      try Task.checkCancellation()
      let result = try await BookService.getBooksList(
        search: search, page: page, size: 1000, session: session)
      guard result.number == page, result.last || !result.content.isEmpty else { throw URLError(.badServerResponse) }
      for book in result.content {
        guard seriesIds.contains(book.seriesId), seen.insert(book.id).inserted else {
          throw URLError(.badServerResponse)
        }
        let status: ReadStatus = book.readProgress.map { $0.completed ? .read : .inProgress } ?? .unread
        matches[book.seriesId]?[book.id] = status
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
