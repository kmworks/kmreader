//
// DatabaseOperator+EpubBookmarks.swift
//
//

import Foundation
import GRDB

extension DatabaseOperator {
  func fetchEpubBookmarks(instanceId: String, bookId: String) throws -> [EpubBookmark] {
    try read { db in
      try EpubBookmark
        .filter(Column("instance_id") == instanceId)
        .filter(Column("book_id") == bookId)
        .fetchAll(db)
        .sorted { lhs, rhs in
          if lhs.chapterIndex != rhs.chapterIndex {
            return lhs.chapterIndex < rhs.chapterIndex
          }
          return lhs.chapterFraction < rhs.chapterFraction
        }
    }
  }

  func epubBookmark(instanceId: String, bookId: String, bookmarkId: UUID) throws -> EpubBookmark? {
    try read { db in
      try EpubBookmark
        .filter(Column("instance_id") == instanceId)
        .filter(Column("book_id") == bookId)
        .filter(Column("id") == bookmarkId)
        .fetchOne(db)
    }
  }

  /// Saves a bookmark and, when the server owns the list, the queued upsert that
  /// replays it. Both rows land in one transaction so a crash cannot leave a
  /// bookmark that the server never learns about.
  func saveEpubBookmark(_ bookmark: EpubBookmark, enqueueRemote: Bool) throws {
    try write { db in
      try save(bookmark, db: db)
      if enqueueRemote {
        try enqueueEpubBookmarkPending(db, bookmark: bookmark, operation: .upsert)
      }
    }
  }

  /// Deletes a bookmark and, when the server owns the list, queues the delete.
  /// The row is gone either way: the server list is the authority for what
  /// remains, so the local cache must not keep a bookmark it just removed.
  func deleteEpubBookmark(_ bookmark: EpubBookmark, enqueueRemote: Bool) throws {
    try write { db in
      _ = try EpubBookmark.deleteOne(db, key: bookmark.id)
      if enqueueRemote {
        try enqueueEpubBookmarkPending(db, bookmark: bookmark, operation: .delete)
      }
    }
  }

  // MARK: - Pending queue

  /// Oldest queued write for the book, or nil when the outbox is drained.
  func nextPendingEpubBookmark(instanceId: String, bookId: String) throws -> PendingEpubBookmark? {
    try read { db in
      try PendingEpubBookmark
        .filter(Column("instance_id") == instanceId)
        .filter(Column("book_id") == bookId)
        .order(Column("updated_at"))
        .limit(1)
        .fetchOne(db)
    }
  }

  /// Books with queued writes, for the replay pass that runs when the app comes
  /// back online instead of on every library book.
  func pendingEpubBookmarkBookIds(instanceId: String) throws -> [String] {
    try read { db in
      try String.fetchAll(
        db,
        sql: """
          SELECT DISTINCT book_id
          FROM \(PendingEpubBookmark.databaseTableName)
          WHERE instance_id = ?
          """,
        arguments: [instanceId]
      )
    }
  }

  /// Acknowledges a replayed write only if no newer local mutation has replaced
  /// it in the meantime.
  func clearPendingEpubBookmark(matching item: PendingEpubBookmark) throws {
    try write { db in
      _ =
        try PendingEpubBookmark
        .filter(Column("instance_id") == item.instanceId)
        .filter(Column("book_id") == item.bookId)
        .filter(Column("bookmark_id") == item.bookmarkId)
        .filter(Column("operation") == item.operation.rawValue)
        .filter(Column("updated_at") == item.updatedAt)
        .deleteAll(db)
    }
  }

  // MARK: - Authoritative replace

  /// Replaces the book's cache with the server list, but only while nothing is
  /// queued: a write that landed during the fetch must not be erased by a list
  /// that predates it. `changed` is false when the cache already matches.
  func replaceEpubBookmarksIfIdle(
    instanceId: String,
    bookId: String,
    bookmarks: [EpubBookmark]
  ) throws -> (replaced: Bool, changed: Bool) {
    try write { db in
      let pending =
        try PendingEpubBookmark
        .filter(Column("instance_id") == instanceId)
        .filter(Column("book_id") == bookId)
        .fetchCount(db)
      guard pending == 0 else { return (false, false) }

      let existing =
        try EpubBookmark
        .filter(Column("instance_id") == instanceId)
        .filter(Column("book_id") == bookId)
        .fetchAll(db)
      guard Set(existing) != Set(bookmarks) else { return (true, false) }

      _ =
        try EpubBookmark
        .filter(Column("instance_id") == instanceId)
        .filter(Column("book_id") == bookId)
        .deleteAll(db)
      for bookmark in bookmarks {
        try save(bookmark, db: db)
      }
      return (true, true)
    }
  }

  // MARK: - One-time seeding

  func epubBookmarksAreSeeded(instanceId: String, bookId: String) throws -> Bool {
    try read { db in
      let state = try EpubBookmarkSyncState.fetchOne(
        db, key: ["instance_id": instanceId, "book_id": bookId])
      return state?.seeded ?? false
    }
  }

  /// Marks the book as offered to the server and queues the local-only rows in
  /// the same transaction, so two concurrent reconciles cannot seed twice.
  func seedEpubBookmarks(
    instanceId: String,
    bookId: String,
    uploads: [EpubBookmark]
  ) throws {
    try write { db in
      var state = EpubBookmarkSyncState(
        instanceId: instanceId,
        bookId: bookId,
        seeded: true,
        updatedAt: Date()
      )
      try state.insert(db)

      for bookmark in uploads {
        try enqueueEpubBookmarkPending(db, bookmark: bookmark, operation: .upsert)
      }
    }
  }

  /// The table's `ON CONFLICT REPLACE` primary key keeps one entry per bookmark,
  /// so the newest operation for an id always wins.
  private func enqueueEpubBookmarkPending(
    _ db: Database,
    bookmark: EpubBookmark,
    operation: PendingEpubBookmark.Operation
  ) throws {
    var pending = PendingEpubBookmark(
      instanceId: bookmark.instanceId,
      bookId: bookmark.bookId,
      bookmarkId: bookmark.id.uuidString,
      operation: operation,
      updatedAt: Date()
    )
    try pending.insert(db)
  }
}
