//
// CollectionService.swift
//
//

import Foundation

nonisolated enum CollectionService {
  private static let apiClient = APIClient.shared

  static func getCollections(
    libraryIds: [String]? = nil,
    page: Int = 0,
    size: Int = 20,
    sort: String? = nil,
    search: String? = nil,
    session: InstanceSession = .current
  ) async throws -> Page<SeriesCollection> {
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

    if let sort {
      queryItems.append(URLQueryItem(name: "sort", value: sort))
    }

    if let search, !search.isEmpty {
      queryItems.append(URLQueryItem(name: "search", value: search))
    }

    return try await apiClient.request(
      path: "/api/v1/collections", queryItems: queryItems, session: session)
  }

  static func getCollection(
    id: String, session: InstanceSession = .current
  ) async throws -> SeriesCollection {
    return try await apiClient.request(path: "/api/v1/collections/\(id)", session: session)
  }

  static func getCollectionThumbnailURL(id: String) -> URL? {
    let baseURL = AppConfig.current.serverURL
    guard !baseURL.isEmpty else { return nil }
    return URL(string: baseURL + "/api/v1/collections/\(id)/thumbnail")
  }

  static func getCollectionSeries(
    collectionId: String,
    page: Int = 0,
    size: Int = 20,
    browseOpts: CollectionSeriesBrowseOptions,
    libraryIds: [String]? = nil,
    ordered: Bool = true,
    session: InstanceSession = .current
  ) async throws -> Page<Series> {
    // Komga's collection endpoint ignores `sort`; unordered collections query
    // the series search API scoped to the collection so sorting works.
    if !ordered {
      var remoteOpts = browseOpts
      if remoteOpts.sortField == .downloadDate {
        remoteOpts.sortField = .dateAdded
      }
      var filters = remoteOpts.toSearchFilters()
      filters.libraryIds = libraryIds
      filters.collectionId = collectionId
      return try await SeriesService.getSeriesList(
        search: SeriesSearch(condition: SeriesSearch.buildCondition(filters: filters)),
        page: page,
        size: size,
        sort: remoteOpts.sortString,
        session: session
      )
    }

    var queryItems = [
      URLQueryItem(name: "page", value: "\(page)"),
      URLQueryItem(name: "size", value: "\(size)"),
    ]

    if let libraryIds = libraryIds, !libraryIds.isEmpty {
      for id in libraryIds where !id.isEmpty {
        queryItems.append(URLQueryItem(name: "library_id", value: id))
      }
    }

    for status in browseOpts.includeSeriesStatuses {
      queryItems.append(URLQueryItem(name: "status", value: status.apiValue))
    }

    for status in browseOpts.includeReadStatuses {
      queryItems.append(URLQueryItem(name: "read_status", value: status.rawValue))
    }

    if let deleted = browseOpts.deletedFilter.effectiveBool {
      queryItems.append(URLQueryItem(name: "deleted", value: String(deleted)))
    }

    if let complete = browseOpts.completeFilter.effectiveBool {
      queryItems.append(URLQueryItem(name: "complete", value: String(complete)))
    }

    // Metadata filters
    if let publishers = browseOpts.metadataFilter.publishers, !publishers.isEmpty {
      for publisher in publishers {
        queryItems.append(URLQueryItem(name: "publisher", value: publisher))
      }
    }

    if let authors = browseOpts.metadataFilter.authors, !authors.isEmpty {
      for author in authors {
        queryItems.append(URLQueryItem(name: "author", value: "\(author),"))
      }
    }

    if let genres = browseOpts.metadataFilter.genres, !genres.isEmpty {
      for genre in genres {
        queryItems.append(URLQueryItem(name: "genre", value: genre))
      }
    }

    if let tags = browseOpts.metadataFilter.tags, !tags.isEmpty {
      for tag in tags {
        queryItems.append(URLQueryItem(name: "tag", value: tag))
      }
    }

    if let languages = browseOpts.metadataFilter.languages, !languages.isEmpty {
      for language in languages {
        queryItems.append(URLQueryItem(name: "language", value: language))
      }
    }

    if let ageRatings = browseOpts.metadataFilter.ageRatings, !ageRatings.isEmpty {
      for ageRating in ageRatings {
        queryItems.append(URLQueryItem(name: "age_rating", value: ageRating))
      }
    }

    if let releaseYears = browseOpts.metadataFilter.releaseYears, !releaseYears.isEmpty {
      for releaseYear in releaseYears {
        queryItems.append(URLQueryItem(name: "release_year", value: releaseYear))
      }
    }

    return try await apiClient.request(
      path: "/api/v1/collections/\(collectionId)/series",
      queryItems: queryItems,
      session: session
    )
  }

  static func createCollection(
    name: String,
    ordered: Bool = false,
    seriesIds: [String] = []
  ) async throws -> SeriesCollection {
    if AppConfig.current.isLocal {
      let instanceId = AppConfig.current.instanceId
      let collection = try await DatabaseOperator.database().createLocalCollection(
        instanceId: instanceId,
        name: name,
        ordered: ordered,
        seriesIds: seriesIds
      )
      await notifyCollectionChanges(
        collectionId: collection.id,
        seriesIds: collection.seriesIds,
        instanceId: instanceId,
        refreshCover: !collection.seriesIds.isEmpty
      )
      return collection
    }

    // Komga requires at least one series when creating a collection.
    guard !seriesIds.isEmpty else {
      throw AppErrorType.validationFailed(message: "Cannot create collection without series")
    }

    let body = ["name": name, "ordered": ordered, "seriesIds": seriesIds] as [String: Any]
    let jsonData = try JSONSerialization.data(withJSONObject: body, options: [.sortedKeys])
    return try await apiClient.request(
      path: "/api/v1/collections",
      method: "POST",
      body: jsonData
    )
  }

  static func deleteCollection(collectionId: String) async throws {
    let instanceId = AppConfig.current.instanceId
    if AppConfig.current.isLocal {
      let seriesIds = try await DatabaseOperator.database().deleteLocalCollection(
        instanceId: instanceId, collectionId: collectionId)
      await notifyCollectionChanges(
        collectionId: collectionId, seriesIds: seriesIds, instanceId: instanceId, refreshCover: false)
      return
    }

    let _: EmptyResponse = try await apiClient.request(
      path: "/api/v1/collections/\(collectionId)",
      method: "DELETE"
    )
    // Delete from local database
    try await DatabaseOperator.database().deleteCollection(id: collectionId, instanceId: instanceId)
    await ContentProjectionNotifier.postCollectionDidChange(collectionId: collectionId, refreshDelay: 0)
    await SyncService.postSidebarProjectionDidChange(instanceId: instanceId)
  }

  static func removeSeriesFromCollection(collectionId: String, seriesIds: [String]) async throws {
    guard !seriesIds.isEmpty else { return }

    if AppConfig.current.isLocal {
      let instanceId = AppConfig.current.instanceId
      let currentIds = try await localCollectionSeriesIds(collectionId: collectionId, instanceId: instanceId)
      let updatedSeriesIds = currentIds.filter { !seriesIds.contains($0) }
      guard !updatedSeriesIds.isEmpty else {
        throw AppErrorType.operationNotAllowed(message: "Cannot remove all series from collection")
      }
      let affected = try await DatabaseOperator.database().updateLocalCollection(
        instanceId: instanceId, collectionId: collectionId, seriesIds: updatedSeriesIds)
      await notifyCollectionChanges(
        collectionId: collectionId, seriesIds: affected, instanceId: instanceId, refreshCover: true)
      return
    }

    // One session across read, patch, and re-sync: leaving the server must not
    // write this collection's ids onto another one.
    let session = InstanceSession.current
    let collection = try await getCollection(id: collectionId, session: session)
    let updatedSeriesIds = collection.seriesIds.filter { !seriesIds.contains($0) }

    guard !updatedSeriesIds.isEmpty else {
      throw AppErrorType.operationNotAllowed(message: "Cannot remove all series from collection")
    }

    try await updateCollectionSeriesIds(
      collectionId: collectionId, seriesIds: updatedSeriesIds, session: session)
    _ = try? await SyncService.syncCollection(id: collectionId, session: session)
    try session.requireActive()
    await ContentProjectionNotifier.postCollectionDidChange(collectionId: collectionId, refreshDelay: 0)
  }

  static func addSeriesToCollection(collectionId: String, seriesIds: [String]) async throws {
    guard !seriesIds.isEmpty else { return }

    if AppConfig.current.isLocal {
      let instanceId = AppConfig.current.instanceId
      var updatedSeriesIds = try await localCollectionSeriesIds(
        collectionId: collectionId, instanceId: instanceId)
      for seriesId in seriesIds where !updatedSeriesIds.contains(seriesId) {
        updatedSeriesIds.append(seriesId)
      }
      let affected = try await DatabaseOperator.database().updateLocalCollection(
        instanceId: instanceId, collectionId: collectionId, seriesIds: updatedSeriesIds)
      await notifyCollectionChanges(
        collectionId: collectionId, seriesIds: affected, instanceId: instanceId, refreshCover: true)
      return
    }

    let session = InstanceSession.current
    let collection = try await getCollection(id: collectionId, session: session)
    var updatedSeriesIds = collection.seriesIds
    for seriesId in seriesIds {
      if !updatedSeriesIds.contains(seriesId) {
        updatedSeriesIds.append(seriesId)
      }
    }

    try await updateCollectionSeriesIds(
      collectionId: collectionId, seriesIds: updatedSeriesIds, session: session)
    _ = try? await SyncService.syncCollection(id: collectionId, session: session)
    try session.requireActive()
    await ContentProjectionNotifier.postCollectionDidChange(collectionId: collectionId, refreshDelay: 0)
  }

  /// Saves a new order for the current members. The caller's ids can be out of
  /// date, so they only decide the order, never the membership.
  static func reorderCollection(collectionId: String, seriesIds: [String]) async throws {
    if AppConfig.current.isLocal {
      let instanceId = AppConfig.current.instanceId
      let currentIds = try await localCollectionSeriesIds(collectionId: collectionId, instanceId: instanceId)
      _ = try await DatabaseOperator.database().updateLocalCollection(
        instanceId: instanceId, collectionId: collectionId, ordered: true,
        seriesIds: currentIds.reordered(following: seriesIds))
      await notifyCollectionChanges(
        collectionId: collectionId, seriesIds: [], instanceId: instanceId, refreshCover: true)
      return
    }

    let session = InstanceSession.current
    let collection = try await getCollection(id: collectionId, session: session)
    let body =
      ["ordered": true, "seriesIds": collection.seriesIds.reordered(following: seriesIds)] as [String: Any]
    let jsonData = try JSONSerialization.data(withJSONObject: body, options: [.sortedKeys])
    let _: EmptyResponse = try await apiClient.request(
      path: "/api/v1/collections/\(collectionId)",
      method: "PATCH",
      body: jsonData,
      session: session
    )
    _ = try? await SyncService.syncCollection(id: collectionId, session: session)
    try session.requireActive()
    await ContentProjectionNotifier.postCollectionDidChange(collectionId: collectionId, refreshDelay: 0)
  }

  private static func localCollectionSeriesIds(collectionId: String, instanceId: String) async throws -> [String] {
    guard
      let item = try await DatabaseOperator.database().fetchCollectionDisplayItem(
        collectionId: collectionId, instanceId: instanceId)
    else {
      throw AppErrorType.resourceNotFound(message: "Collection not found.")
    }
    return item.seriesIds
  }

  private static func notifyCollectionChanges(
    collectionId: String,
    seriesIds: [String],
    instanceId: String,
    refreshCover: Bool
  ) async {
    await ContentProjectionNotifier.postCollectionDidChange(collectionId: collectionId, refreshDelay: 0)
    if refreshCover {
      try? await ThumbnailCache.refreshThumbnail(id: collectionId, type: .collection)
    }
    if seriesIds.count > 20 {
      await ContentProjectionNotifier.postAllSeriesDidChange(refreshDelay: 0)
    } else {
      for seriesId in seriesIds {
        await ContentProjectionNotifier.postSeriesDidChange(seriesId: seriesId, refreshDelay: 0)
      }
    }
    await SyncService.postSidebarProjectionDidChange(instanceId: instanceId)
  }

  private static func updateCollectionSeriesIds(
    collectionId: String, seriesIds: [String], session: InstanceSession
  ) async throws {
    let body = ["seriesIds": seriesIds] as [String: Any]
    let jsonData = try JSONSerialization.data(withJSONObject: body, options: [.sortedKeys])
    let _: EmptyResponse = try await apiClient.request(
      path: "/api/v1/collections/\(collectionId)",
      method: "PATCH",
      body: jsonData,
      session: session
    )
  }

  static func updateCollection(collectionId: String, name: String? = nil, ordered: Bool? = nil)
    async throws
  {
    var body: [String: Any] = [:]
    if let name = name {
      body["name"] = name
    }
    if let ordered = ordered {
      body["ordered"] = ordered
    }
    if AppConfig.current.isLocal {
      let instanceId = AppConfig.current.instanceId
      _ = try await DatabaseOperator.database().updateLocalCollection(
        instanceId: instanceId, collectionId: collectionId, name: name, ordered: ordered)
      await ContentProjectionNotifier.postCollectionDidChange(collectionId: collectionId, refreshDelay: 0)
      return
    }

    let jsonData = try JSONSerialization.data(withJSONObject: body, options: [.sortedKeys])
    let _: EmptyResponse = try await apiClient.request(
      path: "/api/v1/collections/\(collectionId)",
      method: "PATCH",
      body: jsonData
    )
    _ = try? await SyncService.syncCollection(id: collectionId)
    await ContentProjectionNotifier.postCollectionDidChange(collectionId: collectionId, refreshDelay: 0)
  }
}
