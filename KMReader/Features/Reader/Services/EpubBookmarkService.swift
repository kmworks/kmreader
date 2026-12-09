//
// EpubBookmarkService.swift
//
//

import Foundation

/// One EPUB bookmark as kmrs returns it (API v1, capability `epubBookmarks`).
///
/// The location fields are flattened on the wire; `modifiedAt` is server-owned
/// and is never sent back in a PUT body. Timestamps decode as strings because
/// the server's RFC 3339 output decides on its own whether to include fractional
/// seconds, which `JSONDecoder.iso8601` cannot both accept.
nonisolated struct EpubBookmarkDto: Decodable, Sendable {
  let id: String
  let bookId: String
  let chapterIndex: Int
  let chapterHref: String
  let chapterFraction: Double
  let totalProgression: Double
  let chapterTitle: String?
  let createdAt: String
  let modifiedAt: String?
}

/// PUT body for one bookmark: everything except the server-owned metadata.
nonisolated struct EpubBookmarkLocationBody: Encodable, Sendable {
  let chapterIndex: Int
  let chapterHref: String
  let chapterFraction: Double
  let totalProgression: Double
  let chapterTitle: String?
  let createdAt: String
}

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
    let body = try JSONEncoder().encode(location)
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
      _ = try await apiClient.requestData(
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
