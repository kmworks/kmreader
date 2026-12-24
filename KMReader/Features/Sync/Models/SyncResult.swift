//
// SyncResult.swift
//
//

import Foundation

nonisolated struct SyncResult: Sendable {
  let hasFailures: Bool
  let readingProgressSynced: Bool
  /// The instance was left mid-sync; callers must not treat the run as finished.
  var wasCancelled: Bool = false
}
