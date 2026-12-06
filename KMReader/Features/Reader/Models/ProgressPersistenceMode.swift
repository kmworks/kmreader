//
// ProgressPersistenceMode.swift
//
//

import Foundation

/// How a local EPUB position is persisted and whether it should upload.
nonisolated enum ProgressPersistenceMode: Sendable {
  /// Write locally and enqueue for server upload.
  case synced
  /// Hold locally until remote progression is reconciled, then upload.
  case deferred
  /// Server-less local book: persist on device only, never enqueue an upload.
  case localOnly
}
