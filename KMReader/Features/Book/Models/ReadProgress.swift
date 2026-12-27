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

nonisolated extension ReadProgress {
  init(progression: R2Progression, pageCount: Int?, fallbackPage: Int, created: Date? = nil) {
    let fraction = min(max(Double(progression.locator.locations?.totalProgression ?? 0), 0), 1)
    let completed = fraction >= 0.999_999
    let page =
      pageCount.map {
        Self.epubPage(forTotalProgression: fraction, pageCount: $0, completed: completed)
      } ?? fallbackPage
    self.init(
      page: page, completed: completed, readDate: progression.modified,
      created: created ?? progression.modified, lastModified: progression.modified)
  }

  /// The 1-based page containing a whole-book fraction; only a finished book is on
  /// its last page. `totalProgression` is a `Float`, so allow half a Float ULP — its
  /// maximum rounding error — before truncating (e.g. `Float(0.7)` times 100 pages
  /// lands just below 70).
  private static func epubPage(
    forTotalProgression fraction: Double, pageCount: Int, completed: Bool
  ) -> Int {
    let count = max(1, pageCount)
    guard !completed else { return count }
    let tolerance = Double(Float(fraction).ulp) * 0.5 * Double(count)
    return max(1, min(count - 1, Int(fraction * Double(count) + tolerance) + 1))
  }
}
