//
// EpubBookmarkSyncRecords.swift
//
//

import Foundation
import GRDB

/// One queued bookmark write for the server-owning instance.
///
/// The bookmark row itself is the payload of an upsert, so the queue only has to
/// remember which bookmark still needs a request and in which direction. The
/// latest operation for a bookmark replaces the previous one: re-adding and then
/// deleting the same id leaves a single delete to replay.
nonisolated struct PendingEpubBookmark: Codable, Equatable, Sendable {
  enum Operation: String, Codable, Sendable {
    case upsert
    case delete
  }

  var instanceId: String
  var bookId: String
  var bookmarkId: String
  var operation: Operation
  var updatedAt: Date
}

/// Whether a book's local bookmarks have already been offered to the server.
///
/// The flag is what makes seeding a one-time event: without it, a book whose
/// remote list is empty because every bookmark was deleted elsewhere would look
/// identical to a book that has never been uploaded, and the local cache would
/// resurrect those deletions.
nonisolated struct EpubBookmarkSyncState: Codable, Equatable, Sendable {
  var instanceId: String
  var bookId: String
  var seeded: Bool
  var updatedAt: Date
}

nonisolated extension PendingEpubBookmark: FetchableRecord, MutablePersistableRecord {
  nonisolated static let databaseTableName = "epub_bookmark_pending"

  enum CodingKeys: String, CodingKey {
    case instanceId = "instance_id"
    case bookId = "book_id"
    case bookmarkId = "bookmark_id"
    case operation
    case updatedAt = "updated_at"
  }
}

nonisolated extension EpubBookmarkSyncState: FetchableRecord, MutablePersistableRecord {
  nonisolated static let databaseTableName = "epub_bookmark_sync_state"

  enum CodingKeys: String, CodingKey {
    case instanceId = "instance_id"
    case bookId = "book_id"
    case seeded
    case updatedAt = "updated_at"
  }
}
