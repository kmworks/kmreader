//
// ReaderProgressRecordingGate.swift
//
//

import Foundation

/// Record Progress After policy for one book within a reader session. The
/// threshold guards the books an accidental open would change the status of:
/// an unread or finished book records nothing until the reader moves that many
/// pages from where the session started. A book already in progress records
/// any move, and a book that has recorded keeps recording, so its progress
/// follows the reader. Opening a book without moving never records.
struct ReaderProgressRecordingGate {
  let wasInProgress: Bool
  private(set) var hasRecorded = false

  init(wasInProgress: Bool) {
    self.wasInProgress = wasInProgress
  }

  /// Whether the reader may record after moving `distance` pages from where
  /// the session started. The book's last page (`completed`) always records,
  /// and `pageCount` clamps the threshold so a short book can still be
  /// finished.
  func allowsRecording(distance: Int, completed: Bool, pageCount: Int?) -> Bool {
    let threshold = AppConfig.progressRecordingThreshold
    guard threshold > 0 else { return true }
    if completed || hasRecorded { return true }

    var requiredDistance = threshold
    if let pageCount, pageCount > 0 {
      requiredDistance = min(requiredDistance, max(0, pageCount - 1))
    }
    if wasInProgress {
      requiredDistance = min(requiredDistance, 1)
    }
    return distance >= requiredDistance
  }

  /// Whether the reader may record `page` in a book it went back into from the
  /// next one. That book starts at its end without having been read, so pages
  /// near `landingPage` are the way in and pages near `finalPage` the way out:
  /// neither records, even if the book was in progress. Reaching the first page
  /// after leaving the landing always counts, keeping the threshold reachable.
  func allowsRecording(page: Int, landingPage: Int, finalPage: Int) -> Bool {
    if hasRecorded { return true }
    guard page != landingPage else { return false }
    let distance = min(abs(page - landingPage), finalPage - page)
    return page == 1 || distance >= max(1, AppConfig.progressRecordingThreshold)
  }

  mutating func markRecorded() {
    hasRecorded = true
  }
}
