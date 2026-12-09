//
// EpubBookmarkService.swift
//
//

import Foundation

/// The three kmrs bookmark endpoints. Everything here throws `APIError`, so the
/// sync layer can tell a permanent rejection (the request can never succeed)
/// from a transient one (retry when the server is reachable again).
nonisolated enum EpubBookmarkService {
  private static let apiClient = APIClient.shared
  private static let logger = AppLogger(.api)

  static func fetchBookmarks(bookId: String) async throws -> [EpubBookmarkDto] {
    try await apiClient.request(path: collectionPath(bookId: bookId))
  }

  /// Upserts one bookmark; the response carries the server's `modifiedAt`.
  static func saveBookmark(
    bookId: String,
    bookmarkId: String,
    location: EpubBookmarkLocationBody
  ) async throws -> EpubBookmarkDto {
    let encoder = JSONEncoder()
    encoder.dateEncodingStrategy = .iso8601
    let body = try encoder.encode(location)
    return try await apiClient.request(
      path: itemPath(bookId: bookId, bookmarkId: bookmarkId),
      method: "PUT",
      body: body
    )
  }

  /// A 404 means the server already has nothing to delete, which is exactly the
  /// state the queued delete wanted.
  static func deleteBookmark(bookId: String, bookmarkId: String) async throws {
    do {
      let _: EmptyResponse = try await apiClient.request(
        path: itemPath(bookId: bookId, bookmarkId: bookmarkId),
        method: "DELETE"
      )
    } catch let error as APIError where error.statusCode == 404 {
      logger.debug("⏭️ EPUB bookmark already absent on server: \(bookmarkId)")
    }
  }

  /// A permanent rejection cannot succeed on retry, so the queued operation is
  /// dropped instead of blocking the queue forever. 401 is left to the session
  /// authenticator; 408 and 429 stay retryable.
  static func isPermanentRejection(_ error: Error) -> Bool {
    guard let status = (error as? APIError)?.statusCode else { return false }
    return (400..<500).contains(status) && status != 401 && status != 408 && status != 429
  }

  private static func collectionPath(bookId: String) -> String {
    "/api/v1/books/\(bookId)/bookmarks"
  }

  private static func itemPath(bookId: String, bookmarkId: String) -> String {
    "/api/v1/books/\(bookId)/bookmarks/\(bookmarkId)"
  }
}
