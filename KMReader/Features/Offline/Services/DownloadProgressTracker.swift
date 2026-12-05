//
// DownloadProgressTracker.swift
//
//

import Foundation

/// Observable class for tracking download progress on MainActor.
/// Used by OfflineTasksView to display progress percentage.
@MainActor
@Observable
class DownloadProgressTracker {
  static let shared = DownloadProgressTracker()

  /// In-memory progress for UI display (not persisted)
  var progress: [String: Double] = [:]

  /// Current downloading book name
  var currentBookName: String?

  /// Number of books pending download
  var pendingCount: Int = 0

  /// Number of books that failed download
  var failedCount: Int = 0

  /// Token to force UI refreshes when queue-related state changes
  var queueUpdateToken: UUID = UUID()

  @ObservationIgnored private var lastProgressUpdate: [String: Date] = [:]
  @ObservationIgnored private let progressUpdateInterval: TimeInterval = 0.2
  @ObservationIgnored private let progressUpdateDelta = 0.002
  @ObservationIgnored private var progressContinuations: [String: [UUID: AsyncStream<Double>.Continuation]] = [:]

  /// Whether a download is currently active
  var isDownloading: Bool {
    currentBookName != nil
  }

  /// Status message for notification display
  var statusMessage: String? {
    guard isDownloading || pendingCount > 0 || failedCount > 0 else { return nil }

    var parts: [String] = []

    if let name = currentBookName {
      // Truncate long names
      let displayName = name.count > 20 ? String(name.prefix(17)) + "..." : name
      parts.append(String(localized: "Downloading: \(displayName)"))
    }

    if pendingCount > 0 {
      parts.append(String(localized: "\(pendingCount) pending"))
    }

    if failedCount > 0 {
      parts.append(String(localized: "\(failedCount) failed"))
    }

    return parts.joined(separator: " | ")
  }

  private init() {}

  func updateProgress(bookId: String, value: Double) {
    let clampedValue = min(max(value, 0), 1)
    let previousValue = progress[bookId]
    let isTerminalValue = clampedValue == 0 || clampedValue == 1
    let hasMeaningfulDelta = previousValue.map { abs($0 - clampedValue) >= progressUpdateDelta } ?? true

    if !isTerminalValue, !hasMeaningfulDelta {
      return
    }

    let now = Date()
    if !isTerminalValue,
      let lastUpdate = lastProgressUpdate[bookId],
      now.timeIntervalSince(lastUpdate) < progressUpdateInterval
    {
      return
    }

    lastProgressUpdate[bookId] = now
    progress[bookId] = clampedValue
    if let continuations = progressContinuations[bookId] {
      for (_, continuation) in continuations {
        continuation.yield(clampedValue)
      }
      if clampedValue == 1.0 {
        finishProgressStream(for: bookId)
      }
    }
  }

  /// Emits the current progress immediately (if any), then throttled updates,
  /// finishing when the download reaches 1.0 or its progress is cleared.
  func progressStream(for bookId: String) -> AsyncStream<Double> {
    let id = UUID()
    let current = progress[bookId]
    return AsyncStream { continuation in
      if let current {
        continuation.yield(current)
        if current == 1.0 {
          continuation.finish()
          return
        }
      }
      progressContinuations[bookId, default: [:]][id] = continuation
      continuation.onTermination = { [weak self] _ in
        Task { @MainActor [weak self] in
          self?.removeProgressContinuation(bookId: bookId, id: id)
        }
      }
    }
  }

  private func removeProgressContinuation(bookId: String, id: UUID) {
    progressContinuations[bookId]?.removeValue(forKey: id)
    if progressContinuations[bookId]?.isEmpty == true {
      progressContinuations.removeValue(forKey: bookId)
    }
  }

  private func finishProgressStream(for bookId: String) {
    guard let continuations = progressContinuations.removeValue(forKey: bookId) else { return }
    for (_, continuation) in continuations {
      continuation.finish()
    }
  }

  func updateProgress(bookId: String, receivedBytes: Int64, expectedBytes: Int64?) {
    guard let expectedBytes, expectedBytes > 0 else { return }
    updateProgress(bookId: bookId, value: Double(receivedBytes) / Double(expectedBytes))
  }

  func clearProgress(bookId: String) {
    progress.removeValue(forKey: bookId)
    lastProgressUpdate.removeValue(forKey: bookId)
    finishProgressStream(for: bookId)
  }

  func startDownload(bookName: String) {
    currentBookName = bookName
  }

  func finishDownload() {
    currentBookName = nil
  }

  func updateQueueStatus(pending: Int, failed: Int) {
    pendingCount = pending
    failedCount = failed
    queueUpdateToken = UUID()
  }
}
