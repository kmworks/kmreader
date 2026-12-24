//
// BatchOperationController.swift
//
//

import Foundation

/// Sequential per-item execution shared by selection-mode batch actions.
@MainActor
@Observable
final class BatchOperationController {
  private(set) var completedCount = 0
  private(set) var totalCount = 0
  private(set) var isRunning = false

  func run(
    ids: [String],
    operation: (String) async throws -> Void
  ) async -> BatchOperationOutcome {
    guard !isRunning else {
      return BatchOperationOutcome(succeeded: [], failed: ids, firstError: nil)
    }

    isRunning = true
    completedCount = 0
    totalCount = ids.count
    defer { isRunning = false }

    let instanceId = AppConfig.current.instanceId
    var succeeded: [String] = []
    var failed: [String] = []
    var firstError: Error?

    for (index, id) in ids.enumerated() {
      do {
        try Task.checkCancellation()
        // Leaving the server ends the batch; the remaining items must not reach the next one.
        guard AppConfig.current.instanceId == instanceId else { throw CancellationError() }
        try await operation(id)
        succeeded.append(id)
      } catch is CancellationError {
        // Also thrown once the server was left: the remaining items must not reach the next one.
        return BatchOperationOutcome(
          succeeded: succeeded,
          failed: failed + ids.dropFirst(index),
          firstError: CancellationError()
        )
      } catch {
        failed.append(id)
        if firstError == nil {
          firstError = error
        }
      }
      completedCount = index + 1
    }

    return BatchOperationOutcome(succeeded: succeeded, failed: failed, firstError: firstError)
  }
}
