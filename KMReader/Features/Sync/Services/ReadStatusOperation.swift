import Foundation

/// One command covers the complete selection, including membership resolution.
/// Only mutations queue behind each other. Refreshes use ordinary catalog snapshots.
@MainActor
enum ReadStatusOperation {
  case books(seriesId: String?)
  case series

  private static var waiting: [String: [CheckedContinuation<Void, Never>]] = [:]

  func run(
    ids: [String], completed: Bool, session: InstanceSession,
    using controller: BatchOperationController = BatchOperationController()
  ) async -> BatchOperationOutcome {
    let outcome = await controller.runBatch(ids: ids) {
      let result = try await apply(ids: ids, completed: completed, session: session, using: controller)
      if !(result.firstError is CancellationError), session.isActive, !result.succeeded.isEmpty {
        await refresh(result.succeeded, session: session)
      }
      return result
    }
    guard session.isActive, !(outcome.firstError is CancellationError) else { return outcome }
    if let error = outcome.firstError {
      if ids.count == 1 {
        ErrorManager.shared.alert(error: error)
      } else {
        ErrorManager.shared.alertBatchFailure(
          failedCount: outcome.failed.count, totalCount: ids.count, error: error)
      }
    } else if !outcome.succeeded.isEmpty {
      ErrorManager.shared.notify(message: notification(completed: completed))
    }
    return outcome
  }

  private func apply(
    ids: [String], completed: Bool, session: InstanceSession, using controller: BatchOperationController
  ) async throws -> BatchOperationOutcome {
    let id = session.instanceId
    if Self.waiting[id] == nil {
      Self.waiting[id] = []
    } else {
      await withCheckedContinuation { Self.waiting[id, default: []].append($0) }
    }
    defer {
      if Self.waiting[id]?.isEmpty == true {
        Self.waiting[id] = nil
      } else {
        Self.waiting[id]?.removeFirst().resume()
      }
    }
    try Task.checkCancellation()
    try session.requireActive()
    let members: [String: Set<String>]
    if case .series = self, !session.isLocal {
      members = try await SeriesService.readStatusMembers(seriesIds: ids, session: session)
    } else {
      members = [:]
    }
    return await controller.executeItems(ids: ids) { item in
      try session.requireActive()
      if session.isLocal {
        let database = try await DatabaseOperator.database()
        switch self {
        case .books: try await database.setLocalReadStatus(.book(item), completed: completed)
        case .series: try await database.setLocalSeriesReadStatus(seriesId: item, completed: completed)
        }
      } else {
        let target: ReadStatusTarget =
          switch self {
          case .books: .book(item)
          case .series: .series(item, bookIds: members[item] ?? [])
          }
        try await ProgressSyncService.shared.setReadStatus(target, completed: completed, session: session)
      }
    }
  }

  private func refresh(_ ids: [String], session: InstanceSession) async {
    switch self {
    case .books(let seriesId):
      if !session.isLocal {
        if let seriesId, ids.count > 1 {
          _ = try? await SyncService.syncSeriesDetail(seriesId: seriesId, session: session)
          try? await SyncService.syncAllSeriesBooks(seriesId: seriesId, session: session)
        } else {
          let seriesIds: Set<String>
          if let seriesId {
            seriesIds = [seriesId]
          } else {
            seriesIds =
              (try? await DatabaseOperator.database().seriesIds(
                forBooks: ids, instanceId: session.instanceId)) ?? []
          }
          await SyncService.syncVisitedItems(bookIds: Set(ids), seriesIds: seriesIds, session: session)
        }
      }
      guard session.isActive else { return }
      await ContentProjectionNotifier.postBooksAndSeriesDidChange(
        bookIds: ids, instanceId: session.instanceId, reason: .readingProgress)
    case .series:
      await withTaskGroup(of: Void.self) { group in
        for seriesId in ids {
          group.addTask {
            if !session.isLocal {
              _ = try? await SyncService.syncSeriesDetail(seriesId: seriesId, session: session)
              try? await SyncService.syncAllSeriesBooks(seriesId: seriesId, session: session)
            }
            guard session.isActive else { return }
            await ContentProjectionNotifier.postSeriesBooksDidChange(seriesId: seriesId, reason: .readingProgress)
          }
        }
      }
    }
    guard session.isActive else { return }
    await DashboardSectionRefreshNotifier.postReadStatusChanged(source: .manual, reason: "Read status changed")
  }

  private func notification(completed: Bool) -> String {
    switch self {
    case .books:
      completed
        ? String(localized: "notification.book.markedRead") : String(localized: "notification.book.markedUnread")
    case .series:
      completed
        ? String(localized: "notification.series.markedRead") : String(localized: "notification.series.markedUnread")
    }
  }
}
