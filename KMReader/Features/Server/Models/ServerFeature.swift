//
// ServerFeature.swift
//
//

import Foundation

/// A kmrs-private feature named in `features` on `/api/v1/server/info`. kmrs
/// lists a feature that needs setup (komf, update check) only once it is set up.
nonisolated enum ServerFeature: String, Codable, CaseIterable, Sendable {
  case serverStats
  case readingStats
  case smartLists
  case sessions
  case komf
  case trackers
  case updateCheck
  /// Server-owned EPUB bookmarks (kmrs v0.27.6+): the reader list, queued
  /// writes and reload-on-change all depend on this single capability.
  case epubBookmarks
}
