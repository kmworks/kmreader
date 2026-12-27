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
    await runBatch(ids: ids) {
      await executeItems(ids: ids, operation: operation)
    }
  }

  func runBatch(ids: [String], body: () async throws -> BatchOperationOutcome) async -> BatchOperationOutcome {
    guard !isRunning else {
      return BatchOperationOutcome(succeeded: [], failed: ids, firstError: CancellationError())
    }
    isRunning = true
    completedCount = 0
    totalCount = ids.count
    defer { isRunning = false }
    do {
      return try await body()
    } catch {
      return BatchOperationOutcome(succeeded: [], failed: ids, firstError: error)
    }
  }

  func executeItems(ids: [String], operation: (String) async throws -> Void) async -> BatchOperationOutcome {
    var succeeded: [String] = []
    var failed: [String] = []
    var firstError: Error?

    for (index, id) in ids.enumerated() {
      do {
        try Task.checkCancellation()
        try await operation(id)
        succeeded.append(id)
      } catch is CancellationError {
        // Also thrown once the operation's server session ended: stop here so the
        // remaining items never run.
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
