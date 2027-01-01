//
// ReadListService.swift
//
//

import Foundation

nonisolated enum ReadListService {
  private static let apiClient = APIClient.shared

  static func getReadLists(
    libraryIds: [String]? = nil,
    page: Int = 0,
    size: Int = 20,
    sort: String? = nil,
    search: String? = nil,
    session: InstanceSession = .current
  ) async throws -> Page<ReadList> {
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
      path: "/api/v1/readlists", queryItems: queryItems, session: session)
  }

  static func getReadList(id: String, session: InstanceSession = .current) async throws -> ReadList {
    return try await apiClient.request(path: "/api/v1/readlists/\(id)", session: session)
  }

  static func getReadListThumbnailURL(id: String) -> URL? {
    let baseURL = AppConfig.current.serverURL
    guard !baseURL.isEmpty else { return nil }
    return URL(string: baseURL + "/api/v1/readlists/\(id)/thumbnail")
  }

  static func getReadListBooks(
    readListId: String,
    page: Int = 0,
    size: Int = 20,
    browseOpts: ReadListBookBrowseOptions,
    libraryIds: [String]? = nil,
    ordered: Bool = true,
    session: InstanceSession = .current
  ) async throws -> Page<Book> {
    // Komga's read list endpoint ignores `sort`; unordered read lists query
    // the book search API scoped to the read list so sorting works.
    if !ordered {
      var remoteOpts = browseOpts
      if remoteOpts.sortField == .downloadDate {
        remoteOpts.sortField = .dateAdded
      }
      var filters = remoteOpts.toSearchFilters()
      filters.libraryIds = libraryIds
      filters.readListId = readListId
      return try await BookService.getBooksList(
        search: BookSearch(condition: BookSearch.buildCondition(filters: filters)),
        page: page,
        size: size,
        sort: remoteOpts.sortQueryValues,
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

    for status in browseOpts.includeReadStatuses {
      queryItems.append(URLQueryItem(name: "read_status", value: status.rawValue))
    }

    if let deleted = browseOpts.deletedFilter.effectiveBool {
      queryItems.append(URLQueryItem(name: "deleted", value: String(deleted)))
    }

    // Metadata filters
    if let authors = browseOpts.metadataFilter.authors, !authors.isEmpty {
      for author in authors {
        queryItems.append(URLQueryItem(name: "author", value: "\(author),"))
      }
    }

    if let tags = browseOpts.metadataFilter.tags, !tags.isEmpty {
      for tag in tags {
        queryItems.append(URLQueryItem(name: "tag", value: tag))
      }
    }

    return try await apiClient.request(
      path: "/api/v1/readlists/\(readListId)/books",
      queryItems: queryItems,
      session: session
    )
  }

  static func createReadList(
    name: String,
    summary: String = "",
    ordered: Bool = false,
    bookIds: [String] = []
  ) async throws -> ReadList {
    if AppConfig.current.isLocal {
      let instanceId = AppConfig.current.instanceId
      let readList = try await DatabaseOperator.database().createLocalReadList(
        instanceId: instanceId,
        name: name,
        summary: summary,
        ordered: ordered,
        bookIds: bookIds
      )
      await notifyReadListChanges(
        readListId: readList.id,
        bookIds: readList.bookIds,
        instanceId: instanceId,
        refreshCover: !readList.bookIds.isEmpty
      )
      return readList
    }

    // Komga requires at least one book when creating a read list.
    guard !bookIds.isEmpty else {
      throw AppErrorType.validationFailed(message: "Cannot create read list without books")
    }

    let body =
      ["name": name, "summary": summary, "ordered": ordered, "bookIds": bookIds] as [String: Any]
    let jsonData = try JSONSerialization.data(withJSONObject: body, options: [.sortedKeys])
    return try await apiClient.request(
      path: "/api/v1/readlists",
      method: "POST",
      body: jsonData
    )
  }

  static func deleteReadList(readListId: String) async throws {
    let instanceId = AppConfig.current.instanceId
    if AppConfig.current.isLocal {
      let bookIds = try await DatabaseOperator.database().deleteLocalReadList(
        instanceId: instanceId, readListId: readListId)
      await notifyReadListChanges(
        readListId: readListId, bookIds: bookIds, instanceId: instanceId, refreshCover: false)
      return
    }

    let _: EmptyResponse = try await apiClient.request(
      path: "/api/v1/readlists/\(readListId)",
      method: "DELETE"
    )
    // Delete from local database
    try await DatabaseOperator.database().deleteReadList(id: readListId, instanceId: instanceId)
    await ContentProjectionNotifier.postReadListDidChange(readListId: readListId, refreshDelay: 0)
    await SyncService.postSidebarProjectionDidChange(instanceId: instanceId)
  }

  static func removeBooksFromReadList(readListId: String, bookIds: [String]) async throws {
    guard !bookIds.isEmpty else { return }

    if AppConfig.current.isLocal {
      let instanceId = AppConfig.current.instanceId
      let currentIds = try await localReadListBookIds(readListId: readListId, instanceId: instanceId)
      let updatedBookIds = currentIds.filter { !bookIds.contains($0) }
      guard !updatedBookIds.isEmpty else {
        throw AppErrorType.operationNotAllowed(message: "Cannot remove all books from read list")
      }
      let affected = try await DatabaseOperator.database().updateLocalReadList(
        instanceId: instanceId, readListId: readListId, bookIds: updatedBookIds)
      await notifyReadListChanges(
        readListId: readListId, bookIds: affected, instanceId: instanceId, refreshCover: true)
      return
    }

    // One session across read, patch, and re-sync: leaving the server must not
    // write this list's ids onto another one.
    let session = InstanceSession.current
    let readList = try await getReadList(id: readListId, session: session)
    let updatedBookIds = readList.bookIds.filter { !bookIds.contains($0) }

    guard !updatedBookIds.isEmpty else {
      throw AppErrorType.operationNotAllowed(message: "Cannot remove all books from read list")
    }

    try await updateReadListBookIds(readListId: readListId, bookIds: updatedBookIds, session: session)
    _ = try? await SyncService.syncReadList(id: readListId, session: session)
    try session.requireActive()
    await ContentProjectionNotifier.postReadListDidChange(readListId: readListId, refreshDelay: 0)
  }

  static func addBooksToReadList(readListId: String, bookIds: [String]) async throws {
    guard !bookIds.isEmpty else { return }

    if AppConfig.current.isLocal {
      let instanceId = AppConfig.current.instanceId
      var updatedBookIds = try await localReadListBookIds(readListId: readListId, instanceId: instanceId)
      for bookId in bookIds where !updatedBookIds.contains(bookId) {
        updatedBookIds.append(bookId)
      }
      let affected = try await DatabaseOperator.database().updateLocalReadList(
        instanceId: instanceId, readListId: readListId, bookIds: updatedBookIds)
      await notifyReadListChanges(
        readListId: readListId, bookIds: affected, instanceId: instanceId, refreshCover: true)
      return
    }

    let session = InstanceSession.current
    let readList = try await getReadList(id: readListId, session: session)
    var updatedBookIds = readList.bookIds
    for bookId in bookIds {
      if !updatedBookIds.contains(bookId) {
        updatedBookIds.append(bookId)
      }
    }

    try await updateReadListBookIds(readListId: readListId, bookIds: updatedBookIds, session: session)
    _ = try? await SyncService.syncReadList(id: readListId, session: session)
    try session.requireActive()
    await ContentProjectionNotifier.postReadListDidChange(readListId: readListId, refreshDelay: 0)
  }

  /// Saves a new order for the current members. The caller's ids can be out of
  /// date, so they only decide the order, never the membership.
  static func reorderReadList(readListId: String, bookIds: [String]) async throws {
    if AppConfig.current.isLocal {
      let instanceId = AppConfig.current.instanceId
      let currentIds = try await localReadListBookIds(readListId: readListId, instanceId: instanceId)
      _ = try await DatabaseOperator.database().updateLocalReadList(
        instanceId: instanceId, readListId: readListId, ordered: true,
        bookIds: currentIds.reordered(following: bookIds))
      await notifyReadListChanges(
        readListId: readListId, bookIds: [], instanceId: instanceId, refreshCover: true)
      return
    }

    let session = InstanceSession.current
    let readList = try await getReadList(id: readListId, session: session)
    let body =
      ["ordered": true, "bookIds": readList.bookIds.reordered(following: bookIds)] as [String: Any]
    let jsonData = try JSONSerialization.data(withJSONObject: body, options: [.sortedKeys])
    let _: EmptyResponse = try await apiClient.request(
      path: "/api/v1/readlists/\(readListId)",
      method: "PATCH",
      body: jsonData,
      session: session
    )
    _ = try? await SyncService.syncReadList(id: readListId, session: session)
    try session.requireActive()
    await ContentProjectionNotifier.postReadListDidChange(readListId: readListId, refreshDelay: 0)
  }

  private static func localReadListBookIds(readListId: String, instanceId: String) async throws -> [String] {
    guard
      let item = try await DatabaseOperator.database().fetchReadListDisplayItem(
        readListId: readListId, instanceId: instanceId)
    else {
      throw AppErrorType.resourceNotFound(message: "Read list not found.")
    }
    return item.bookIds
  }

  private static func notifyReadListChanges(
    readListId: String,
    bookIds: [String],
    instanceId: String,
    refreshCover: Bool
  ) async {
    await ContentProjectionNotifier.postReadListDidChange(readListId: readListId, refreshDelay: 0)
    if refreshCover {
      try? await ThumbnailCache.refreshThumbnail(id: readListId, type: .readlist)
    }
    if !bookIds.isEmpty {
      await ContentProjectionNotifier.postBooksDidChange(bookIds: bookIds, refreshDelay: 0)
    }
    await SyncService.postSidebarProjectionDidChange(instanceId: instanceId)
  }

  private static func updateReadListBookIds(
    readListId: String, bookIds: [String], session: InstanceSession
  ) async throws {
    let body = ["bookIds": bookIds] as [String: Any]
    let jsonData = try JSONSerialization.data(withJSONObject: body, options: [.sortedKeys])
    let _: EmptyResponse = try await apiClient.request(
      path: "/api/v1/readlists/\(readListId)",
      method: "PATCH",
      body: jsonData,
      session: session
    )
  }

  static func updateReadList(
    readListId: String, name: String? = nil, summary: String? = nil, ordered: Bool? = nil
  ) async throws {
    var body: [String: Any] = [:]
    if let name = name {
      body["name"] = name
    }
    if let summary = summary {
      body["summary"] = summary
    }
    if let ordered = ordered {
      body["ordered"] = ordered
    }
    if AppConfig.current.isLocal {
      let instanceId = AppConfig.current.instanceId
      _ = try await DatabaseOperator.database().updateLocalReadList(
        instanceId: instanceId, readListId: readListId, name: name, summary: summary, ordered: ordered)
      await ContentProjectionNotifier.postReadListDidChange(readListId: readListId, refreshDelay: 0)
      return
    }

    let jsonData = try JSONSerialization.data(withJSONObject: body, options: [.sortedKeys])
    let _: EmptyResponse = try await apiClient.request(
      path: "/api/v1/readlists/\(readListId)",
      method: "PATCH",
      body: jsonData
    )
    _ = try? await SyncService.syncReadList(id: readListId)
    await ContentProjectionNotifier.postReadListDidChange(readListId: readListId, refreshDelay: 0)
  }
}
