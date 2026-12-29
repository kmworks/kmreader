//
// BookBatchActions.swift
//
//

import Foundation

@MainActor
enum BookBatchActions {
  static func queueDownloads(
    ids: [String],
    instanceId: String
  ) async -> BatchOperationOutcome {
    guard let database = try? await DatabaseOperator.database() else {
      return BatchOperationOutcome(succeeded: [], failed: ids, firstError: nil)
    }
    let queuedCount = await database.queueBooksOffline(bookIds: ids, instanceId: instanceId)
    // Explicit intent supersedes staged cancellations even for books already pending.
    await OfflineManager.shared.cancelPendingDeletions(forBookIds: ids, instanceId: instanceId)
    if queuedCount > 0 {
      OfflineManager.shared.triggerSync(instanceId: instanceId)
      ErrorManager.shared.notify(
        message: String(
          format: String(localized: "Queued %lld books for offline reading."),
          Int64(queuedCount)
        )
      )
    } else {
      ErrorManager.shared.notify(
        message: String(localized: "No new books were added to the offline queue.")
      )
    }
    return BatchOperationOutcome(succeeded: ids, failed: [], firstError: nil)
  }

  static func deleteFiles(
    ids: [String],
    instanceId: String,
    using controller: BatchOperationController
  ) async -> BatchOperationOutcome {
    let session = APIClient.shared.session
    let outcome = await controller.run(ids: ids) { bookId in
      try await BookDeletionService.deleteBook(bookId: bookId, session: session)
    }

    guard !(outcome.firstError is CancellationError) else { return outcome }

    if !outcome.succeeded.isEmpty {
      await DashboardSectionRefreshNotifier.post(
        sections: DashboardSectionRefreshNotifier.bookContentSections
          .union(DashboardSectionRefreshNotifier.seriesContentSections),
        source: .manual,
        reason: "Book files batch deleted"
      )
    }

    if let firstError = outcome.firstError {
      ErrorManager.shared.alertBatchFailure(
        failedCount: outcome.failed.count,
        totalCount: outcome.totalCount,
        error: firstError
      )
    } else {
      ErrorManager.shared.notify(
        message: String(localized: "batch.books.deleted \(outcome.succeeded.count)")
      )
    }

    return outcome
  }
}
