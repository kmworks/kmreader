//
// ReadProgress.swift
//
//

import Foundation

nonisolated struct ReadProgress: Codable, Equatable, Hashable, Sendable {
  let page: Int
  let completed: Bool
  let readDate: Date
  let created: Date
  let lastModified: Date

  /// Tolerance for client/server clock skew when comparing a queued position's date
  /// against the server's `lastModified`. NTP-synced devices typically agree within
  /// a second; 60s is generous and avoids false positives without weakening the guard.
  static let clockSkewTolerance: TimeInterval = 60

  /// Whether the server recorded this after a position was queued on this device.
  func supersedesPosition(queuedAt date: Date) -> Bool {
    lastModified > date.addingTimeInterval(Self.clockSkewTolerance)
  }
}
