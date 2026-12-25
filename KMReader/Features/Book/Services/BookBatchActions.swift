//
// BookBatchActions.swift
//
//

import Foundation

@MainActor
enum BookBatchActions {
  static func mark(
    ids: [String],
    read: Bool,
    instanceId: String,
    seriesId: String? = nil,
    using controller: BatchOperationController
  ) async -> BatchOperationOutcome {
    let isLocal = AppConfig.current.isLocal
    let session = APIClient.shared.session
    let outcome = await controller.run(ids: ids) { bookId in
      if isLocal {
        if read {
          try await LocalBookOrganizer.markAsRead(bookId: bookId, showsNotification: false)
        } else {
          try await LocalBookOrganizer.markAsUnread(bookId: bookId, showsNotification: false)
        }
      } else if read {
        try await BookService.markAsRead(bookId: bookId, session: session)
      } else {
        try await BookService.markAsUnread(bookId: bookId, session: session)
      }
    }

    // The server was left mid-batch: skip follow-up syncs and notices for it.
    guard !(outcome.firstError is CancellationError) else { return outcome }

    if !isLocal, !outcome.succeeded.isEmpty {
      if let seriesId {
        _ = try? await SyncService.syncSeriesDetail(seriesId: seriesId, session: session)
        try? await SyncService.syncAllSeriesBooks(seriesId: seriesId, session: session)
        guard session.isActive else { return outcome }
        await ContentProjectionNotifier.postSeriesBooksDidChange(
          seriesId: seriesId,
          reason: .readingProgress
        )
      } else {
        await SyncService.syncVisitedItems(
          bookIds: Set(outcome.succeeded),
          seriesIds: await seriesIds(
            forBookIds: outcome.succeeded,
            instanceId: instanceId
          ),
          session: session
        )
        guard session.isActive else { return outcome }
        await ContentProjectionNotifier.postBooksAndSeriesDidChange(
          bookIds: outcome.succeeded,
          instanceId: instanceId,
          reason: .readingProgress
        )
      }
      await DashboardSectionRefreshNotifier.postReadStatusChanged(
        source: .manual,
        reason: "Books read status changed"
      )
    }

    if let firstError = outcome.firstError {
      ErrorManager.shared.alertBatchFailure(
        failedCount: outcome.failed.count,
        totalCount: outcome.totalCount,
        error: firstError
      )
    } else if read {
      ErrorManager.shared.notify(message: String(localized: "notification.book.markedRead"))
    } else {
      ErrorManager.shared.notify(message: String(localized: "notification.book.markedUnread"))
    }

    return outcome
  }

  static func queueDownloads(
    ids: [String],
    instanceId: String
  ) async -> BatchOperationOutcome {
    guard let database = try? await DatabaseOperator.database() else {
      return BatchOperationOutcome(succeeded: [], failed: ids, firstError: nil)
    }
    let queuedCount = await database.queueBooksOffline(bookIds: ids, instanceId: instanceId)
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

  private static func seriesIds(forBookIds bookIds: [String], instanceId: String) async -> Set<String> {
    guard let database = try? await DatabaseOperator.database() else { return [] }
    var ids: Set<String> = []
    for bookId in bookIds {
      if let item = try? await database.fetchBookDisplayItem(
        bookId: bookId,
        instanceId: instanceId
      ) {
        ids.insert(item.book.seriesId)
      }
    }
    return ids
  }
}
