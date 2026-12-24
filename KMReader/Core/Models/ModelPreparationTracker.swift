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

  private var archives: [String: ModelArchive] = [:]
  private var fractions: [String: Double] = [:]

  /// Overlapping preparations of one model keep it marked until the last one ends.
  @ObservationIgnored private var activeCounts: [String: Int] = [:]

  func preparingArchives(for purpose: ModelPurpose) -> [ModelArchive] {
    archives.values.filter { $0.purpose == purpose }
  }

  func isPreparing(_ storageKey: String) -> Bool {
    archives[storageKey] != nil
  }

  func progress(for storageKey: String) -> Double? {
    fractions[storageKey]
  }

  func begin(_ archive: ModelArchive) -> @MainActor @Sendable (Double) -> Void {
    let storageKey = archive.storageKey
    activeCounts[storageKey, default: 0] += 1
    if archives[storageKey] == nil {
      archives[storageKey] = archive
    }
    return { fraction in
      self.fractions[storageKey] = fraction
    }
  }

  func end(_ storageKey: String) {
    let remaining = (activeCounts[storageKey] ?? 1) - 1
    guard remaining <= 0 else {
      activeCounts[storageKey] = remaining
      return
    }
    activeCounts[storageKey] = nil
    archives[storageKey] = nil
    fractions[storageKey] = nil
  }
}
