//
// EpubBookmarkDto.swift
//
//

import Foundation

/// One EPUB bookmark as kmrs returns it (capability `epubBookmarks`).
///
/// The location fields are flattened on the wire; `modifiedAt` is server-owned
/// and advances on every server-side write.
nonisolated struct EpubBookmarkDto: Decodable, Sendable {
  let id: String
  let bookId: String
  let chapterIndex: Int
  let chapterHref: String
  let chapterFraction: Double
  let totalProgression: Double
  let chapterTitle: String?
  let createdAt: Date
  let modifiedAt: Date?

  /// Unreadable ids are dropped: kmrs only accepts UUIDs, so anything else
  /// cannot be addressed by a later PUT or DELETE.
  func toBookmark(instanceId: String, bookId: String) -> EpubBookmark? {
    guard let id = UUID(uuidString: id) else { return nil }
    return EpubBookmark(
      id: id,
      instanceId: instanceId,
      bookId: bookId,
      chapterIndex: max(chapterIndex, 0),
      chapterHref: chapterHref,
      chapterFraction: Self.clamp(chapterFraction),
      totalProgression: Self.clamp(totalProgression),
      chapterTitle: chapterTitle?.isEmpty == true ? nil : chapterTitle,
      createdAt: createdAt,
      modifiedAt: modifiedAt ?? createdAt
    )
  }

  private static func clamp(_ value: Double) -> Double {
    guard value.isFinite else { return 0 }
    return min(max(value, 0), 1)
  }
}
