//
// EpubBookmarkSyncState.swift
//
//

import Foundation

/// Whether a book's local bookmarks have already been offered to the server.
///
/// The flag makes seeding a one-time event: without it, a book whose remote
/// list is empty because every bookmark was deleted elsewhere would look
/// identical to a book that has never been uploaded, and the local cache would
/// resurrect those deletions.
nonisolated struct EpubBookmarkSyncState: Codable, Equatable, Sendable {
  var instanceId: String
  var bookId: String
  var seeded: Bool
  var updatedAt: Date
}
