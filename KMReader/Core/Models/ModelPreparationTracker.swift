//
// ModelPreparationTracker.swift
//
//

import Foundation

/// Download and preparation state of catalog models, keyed by `ModelArchive.storageKey`.
/// The services report into it and the model pages only read it, so a running preparation
/// stays visible after its page is left and reopened.
@MainActor
@Observable
final class ModelPreparationTracker {
  static let shared = ModelPreparationTracker()

  private(set) var preparingKeys: Set<String> = []
  /// Download fraction per preparing model; absent until the download size is known.
  private(set) var fractions: [String: Double] = [:]

  /// Overlapping preparations of one model keep it marked until the last one ends.
  @ObservationIgnored private var activeCounts: [String: Int] = [:]
  @ObservationIgnored private var lastUpdate: [String: Date] = [:]
  @ObservationIgnored private let updateInterval: TimeInterval = 0.1

  func isPreparing(_ storageKey: String) -> Bool {
    preparingKeys.contains(storageKey)
  }

  func progress(for storageKey: String) -> Double? {
    fractions[storageKey]
  }

  func begin(_ storageKey: String) {
    activeCounts[storageKey, default: 0] += 1
    guard preparingKeys.insert(storageKey).inserted else { return }
    fractions[storageKey] = nil
    lastUpdate[storageKey] = nil
  }

  func end(_ storageKey: String) {
    let remaining = (activeCounts[storageKey] ?? 1) - 1
    guard remaining <= 0 else {
      activeCounts[storageKey] = remaining
      return
    }
    activeCounts[storageKey] = nil
    preparingKeys.remove(storageKey)
    fractions[storageKey] = nil
    lastUpdate[storageKey] = nil
  }

  /// Progress callback for a download, safe to call from any context. Reports reach the
  /// observable state at most ten times a second, always including the first and the last.
  nonisolated func progressHandler(for storageKey: String) -> @Sendable (Int64, Int64?) -> Void {
    { received, expected in
      Task { @MainActor in
        self.report(storageKey, received: received, expected: expected)
      }
    }
  }

  private func report(_ storageKey: String, received: Int64, expected: Int64?) {
    guard preparingKeys.contains(storageKey), let expected, expected > 0 else { return }
    let fraction = min(1, Double(received) / Double(expected))
    // Reports are delivered through unordered tasks, so a late one must not move the bar back.
    if let current = fractions[storageKey], fraction <= current { return }
    let now = Date()
    let isFirst = fractions[storageKey] == nil
    let isDue = now.timeIntervalSince(lastUpdate[storageKey] ?? .distantPast) >= updateInterval
    guard isFirst || fraction >= 1 || isDue else { return }
    fractions[storageKey] = fraction
    lastUpdate[storageKey] = now
  }
}
