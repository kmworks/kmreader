//
// DownloadFilteredScanCursor.swift
//
//

import Foundation

/// How far a list filtered by local download status has read the server.
nonisolated struct DownloadFilteredScanCursor: Sendable {
  /// First server page that hasn't been fetched yet.
  var nextPage = 0
  var reachedEnd = false
  /// Matches from fetched pages that didn't fit into the last load. The next one
  /// starts with them, because their server page isn't read again.
  var remainingIDs: [String] = []

  var hasMore: Bool {
    !remainingIDs.isEmpty || !reachedEnd
  }
}
