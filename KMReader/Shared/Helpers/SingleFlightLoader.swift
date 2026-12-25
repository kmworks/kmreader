//
// SingleFlightLoader.swift
//
//

import Foundation

/// Serializes a view's loads so a replacement `.task` waits for a cancelled load
/// to unwind instead of seeing `isLoading` and skipping without loading.
@MainActor
final class SingleFlightLoader {
  private var active: Task<Void, Never>?

  /// Waits for any in-flight load, then runs `operation`. Returns `true` only when
  /// `operation` ran and finished without this caller being cancelled.
  func run(_ operation: @escaping @MainActor () async -> Void) async -> Bool {
    while let active {
      await active.value
      if Task.isCancelled { return false }
    }
    let task = Task { @MainActor in
      await operation()
      self.active = nil
    }
    active = task
    await withTaskCancellationHandler {
      await task.value
    } onCancel: {
      task.cancel()
    }
    return !Task.isCancelled
  }
}
