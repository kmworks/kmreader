//
// PendingEpubBookmark.swift
//
//

import Foundation

/// One queued bookmark write for a server-owning (`epubBookmarks`) instance.
///
/// The bookmark row itself is the payload of an upsert, so the queue only
/// remembers which bookmark needs a request and in which direction. The latest
/// operation for a bookmark replaces the previous one, and acknowledgments
/// match both `operation` and `updatedAt` so an in-flight reply never clears a
/// newer local mutation.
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
