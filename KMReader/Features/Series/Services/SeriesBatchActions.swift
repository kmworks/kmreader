//
// SeriesBatchActions.swift
//
//

import Foundation

@MainActor
enum SeriesBatchActions {
  static func deleteFiles(
    ids: [String],
    instanceId: String,
    using controller: BatchOperationController
  ) async -> BatchOperationOutcome {
    let session = APIClient.shared.session
    let outcome = await controller.run(ids: ids) { seriesId in
      try await SeriesDeletionService.deleteSeries(seriesId: seriesId, session: session)
    }

    guard !(outcome.firstError is CancellationError) else { return outcome }

    if !outcome.succeeded.isEmpty {
      await DashboardSectionRefreshNotifier.postSeriesContentChanged(
        source: .manual,
        reason: "Series files batch deleted"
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
        message: String(localized: "batch.series.deleted \(outcome.succeeded.count)")
      )
    }

    return outcome
  }

  static func queueDownloads(
    ids: [String],
    instanceId: String,
    unreadLimit: Int?,
    using controller: BatchOperationController
  ) async -> BatchOperationOutcome {
    let session = APIClient.shared.session
    let outcome = await controller.run(ids: ids) { seriesId in
      // Best-effort refresh: already-synced books can still be queued while offline,
      // but leaving the server ends the batch.
      do {
        try await SyncService.syncAllSeriesBooks(seriesId: seriesId, session: session)
      } catch is CancellationError {
        throw CancellationError()
      } catch {}
      let database = try await DatabaseOperator.database()
      if let unreadLimit {
        await database.downloadSeriesUnreadOffline(
          seriesId: seriesId, instanceId: instanceId, limit: unreadLimit)
      } else {
        await database.downloadSeriesOffline(seriesId: seriesId, instanceId: instanceId)
      }
    }

    if let firstError = outcome.firstError {
      ErrorManager.shared.alertBatchFailure(
        failedCount: outcome.failed.count,
        totalCount: outcome.totalCount,
        error: firstError
      )
    } else if !outcome.succeeded.isEmpty {
      ErrorManager.shared.notify(
        message: String(localized: "notification.series.offlineDownloadQueued")
      )
    }
    return outcome
  }

  static func updateOfflinePolicy(
    ids: [String],
    instanceId: String,
    policy: OfflinePolicy,
    limit: Int?,
    using controller: BatchOperationController
  ) async -> BatchOperationOutcome {
    let session = APIClient.shared.session
    let outcome = await controller.run(ids: ids) { seriesId in
      if policy != .manual {
        do {
          try await SyncService.syncAllSeriesBooks(seriesId: seriesId, session: session)
        } catch is CancellationError {
          throw CancellationError()
        } catch {}
      }
      let database = try await DatabaseOperator.database()
      if let limit {
        await database.updateSeriesOfflinePolicy(
          seriesId: seriesId, instanceId: instanceId, policy: policy, limit: limit)
      } else {
        await database.updateSeriesOfflinePolicy(
          seriesId: seriesId, instanceId: instanceId, policy: policy)
      }
    }

    if let firstError = outcome.firstError {
      ErrorManager.shared.alertBatchFailure(
        failedCount: outcome.failed.count,
        totalCount: outcome.totalCount,
        error: firstError
      )
    } else if !outcome.succeeded.isEmpty {
      ErrorManager.shared.notify(
        message: String(localized: "notification.series.offlinePolicyUpdated")
      )
    }
    return outcome
  }

  static func matchWithKomf(
    ids: [String],
    using controller: BatchOperationController
  ) async -> BatchOperationOutcome {
    let session = APIClient.shared.session
    let outcome = await controller.run(ids: ids) { seriesId in
      do {
        let series = try await SeriesService.getOneSeries(id: seriesId, session: session)
        try await KomfActions.submitMatch(
          libraryId: series.libraryId,
          seriesId: seriesId,
          seriesTitle: series.metadata.title
        )
      } catch {
        await KomfIntegrationStore.shared.handleConflictIfNeeded(error)
        throw error
      }
    }

    if let firstError = outcome.firstError {
      ErrorManager.shared.alertBatchFailure(
        failedCount: outcome.failed.count,
        totalCount: outcome.totalCount,
        error: firstError
      )
    } else {
      ErrorManager.shared.notify(
        message: String(localized: "batch.series.komfQueued \(outcome.succeeded.count)")
      )
    }

    return outcome
  }
}
