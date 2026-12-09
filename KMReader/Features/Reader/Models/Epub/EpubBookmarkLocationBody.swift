//
// EpubBookmarkLocationBody.swift
//
//

import Foundation

/// PUT body for one bookmark: everything except the server-owned metadata.
///
/// Field limits mirror kmrs validation (UTF-8 byte counts, not characters) so
/// an upload is never rejected as malformed.
nonisolated struct EpubBookmarkLocationBody: Encodable, Sendable {
  private static let maxHrefBytes = 8192
  private static let maxTitleBytes = 4096

  let chapterIndex: Int
  let chapterHref: String
  let chapterFraction: Double
  let totalProgression: Double
  let chapterTitle: String?
  let createdAt: Date

  /// Null when the href is blank or too long to address on the server.
  init?(bookmark: EpubBookmark) {
    let href = bookmark.chapterHref.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !href.isEmpty, href.utf8.count <= Self.maxHrefBytes else { return nil }
    self.chapterIndex = max(bookmark.chapterIndex, 0)
    self.chapterHref = href
    self.chapterFraction = Self.clamp(bookmark.chapterFraction)
    self.totalProgression = Self.clamp(bookmark.totalProgression)
    if let title = bookmark.chapterTitle, !title.isEmpty {
      self.chapterTitle = Self.truncatedUTF8(title, maxBytes: Self.maxTitleBytes)
    } else {
      self.chapterTitle = nil
    }
    self.createdAt = bookmark.createdAt
  }

  private static func clamp(_ value: Double) -> Double {
    guard value.isFinite else { return 0 }
    return min(max(value, 0), 1)
  }

  private static func truncatedUTF8(_ value: String, maxBytes: Int) -> String {
    guard value.utf8.count > maxBytes else { return value }
    var endIndex = value.startIndex
    var byteCount = 0
    while endIndex < value.endIndex {
      let nextIndex = value.index(after: endIndex)
      let characterBytes = value[endIndex..<nextIndex].utf8.count
      guard byteCount + characterBytes <= maxBytes else { break }
      byteCount += characterBytes
      endIndex = nextIndex
    }
    return String(value[..<endIndex])
  }
}
