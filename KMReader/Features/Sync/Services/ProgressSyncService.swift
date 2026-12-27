//
// ProgressSyncService.swift
//
//

import Foundation
import OSLog

@globalActor
actor ProgressSyncService {
  static let shared = ProgressSyncService()

  private let logger = AppLogger(.sync)
  private var isSyncing = false
  private var idleWaiters: [CheckedContinuation<Void, Never>] = []
  private var inFlightUpload: (instanceId: String, bookId: String)?
  private var manualMutationCount = 0
  private var stateWaiters: [CheckedContinuation<Void, Never>] = []

  private init() {}

  /// Runs a manual read-status change without racing queued uploads for
  /// `session`: new uploads wait until it finishes, and it waits for the one
  /// upload already in flight so the server applies them in order.
  func runExclusivelyWithReplay<T: Sendable>(
    session: InstanceSession,
    operation: () async throws -> T
  ) async throws -> T {
    try session.requireActive()
    manualMutationCount += 1
    defer {
      manualMutationCount -= 1
      resumeStateWaiters()
    }
    while let inFlightUpload, inFlightUpload.instanceId == session.instanceId {
      await withCheckedContinuation { stateWaiters.append($0) }
    }
    // The wait can outlast the session, and the change must not reach the next server.
    try session.requireActive()
    return try await operation()
  }

  /// A read status set by hand replaces any position still waiting for upload.
  func discardPendingProgress(bookId: String, instanceId: String) async {
    await DatabaseOperator.databaseIfConfigured()?
      .deletePendingProgress(bookId: bookId, instanceId: instanceId)
  }

  func discardPendingProgress(seriesId: String, instanceId: String) async {
    await DatabaseOperator.databaseIfConfigured()?
      .deletePendingProgress(seriesId: seriesId, instanceId: instanceId)
  }

  /// Sends queued progress to the server. When a push is already in
  /// flight (e.g. the reconnect handler and the foreground handler fired
  /// together), waits for it instead of skipping, so every caller can treat
  /// the server state as converged once this returns and safely pull after.
  func syncPendingProgress(instanceId: String, showsNotifications: Bool = true) async {
    let session = APIClient.shared.session
    guard !Task.isCancelled, session.instanceId == instanceId, session.isActive else { return }
    guard instanceId != LocalInstance.instanceId else { return }
    logger.debug("🚀 Starting pending progress sync for instance \(instanceId)")

    if isSyncing {
      logger.info("⏳ Progress sync already in progress, waiting for it")
      await withCheckedContinuation { continuation in
        if isSyncing {
          idleWaiters.append(continuation)
        } else {
          continuation.resume()
        }
      }
      await syncPendingProgress(instanceId: instanceId, showsNotifications: showsNotifications)
      return
    }

    guard session.isActive else { return }
    guard !AppConfig.isOffline else {
      logger.info("⏭️ Still offline, skipping progress sync")
      return
    }

    isSyncing = true
    defer {
      isSyncing = false
      let waiters = idleWaiters
      idleWaiters.removeAll()
      for waiter in waiters {
        waiter.resume()
      }
      resumeStateWaiters()
      logger.debug("🏁 Finished pending progress sync for instance \(instanceId)")
    }

    guard let database = await DatabaseOperator.databaseIfConfigured() else {
      logger.warning("⚠️ Skipping pending progress sync because database is not configured")
      return
    }

    let pending = await database.fetchPendingProgress(instanceId: instanceId)

    guard !pending.isEmpty else {
      logger.info("✅ No pending progress to sync")
      return
    }

    logger.info("🔄 Syncing \(pending.count) pending progress items")

    var successCount = 0
    var failureCount = 0
    var ignoredConflictCount = 0
    var ignoredNonRetryableCount = 0
    var skippedStaleCount = 0
    var rejectedItems: [(item: PendingProgressSummary, statusCode: Int, error: APIError)] = []
    var completedBookIds = Set<String>()
    var staleSkippedBookIds = Set<String>()

    for snapshot in pending {
      guard !Task.isCancelled, session.isActive else { return }
      guard
        let item = await livePendingItem(
          bookId: snapshot.bookId, session: session, database: database)
      else { continue }
      inFlightUpload = (instanceId, item.bookId)
      defer {
        inFlightUpload = nil
        resumeStateWaiters()
      }
      logger.debug(
        "🧾 Sync pending item id=\(item.id), book=\(item.bookId), page=\(item.page), completed=\(item.completed), hasProgressionData=\(item.progressionData != nil), createdAt=\(item.createdAt.ISO8601Format())"
      )
      do {
        let outcome = try await syncProgressItem(item, session: session)

        switch outcome {
        case .replayed:
          try await database.deletePendingProgress(matching: item)
          successCount += 1
          logger.debug("🧹 Removed synced pending item id=\(item.id)")
          if item.completed {
            completedBookIds.insert(item.bookId)
          }
        case .skippedStale:
          try await database.deletePendingProgress(matching: item)
          skippedStaleCount += 1
          logger.debug("🧹 Removed stale pending item id=\(item.id) without replaying to server")
          staleSkippedBookIds.insert(item.bookId)
        case .skippedUnverified:
          failureCount += 1
          logger.debug("⏸️ Kept pending item id=\(item.id) queued: freshness check failed")
        }
      } catch is CancellationError {
        // The instance was left. The item stays queued for the next sign-in.
        return
      } catch {
        if let apiError = error as? APIError {
          if apiError.isConflict {
            logger.info(
              "⏭️ Ignored progress conflict (409) for book \(item.bookId) (pending id=\(item.id))"
            )
            do {
              try await database.deletePendingProgress(matching: item)
            } catch {
              logger.error("Failed to remove rejected progress: \(error.localizedDescription)")
            }
            ignoredConflictCount += 1
            if item.completed {
              completedBookIds.insert(item.bookId)
            } else if item.progressionData == nil {
              staleSkippedBookIds.insert(item.bookId)
            }
            continue
          }

          // A missing session or a busy server says nothing about the position itself.
          // Rejections are confirmed together after the loop, so a run never sends one
          // probe per item and never trusts an answer older than the failures it judges.
          if let statusCode = apiError.statusCode, (400..<500).contains(statusCode),
            ![401, 408, 429].contains(statusCode)
          {
            rejectedItems.append((item: item, statusCode: statusCode, error: apiError))
            continue
          }
        }
        logger.error(
          "❌ Failed to sync progress for book \(item.bookId) (pending id=\(item.id)): \(error.localizedDescription)"
        )
        failureCount += 1
      }
    }

    if !rejectedItems.isEmpty {
      let failedAt = ContinuousClock.now
      let confirmed = await ServerEndpointProbeService.isServerAnswering(session, failedAt: failedAt)
      guard !Task.isCancelled, session.isActive else { return }
      if confirmed {
        for rejected in rejectedItems {
          logger.info(
            "⏭️ Ignored non-retryable progress error (\(rejected.statusCode)) for book \(rejected.item.bookId) (pending id=\(rejected.item.id))"
          )
          do {
            try await database.deletePendingProgress(matching: rejected.item)
          } catch {
            logger.error("Failed to remove rejected progress: \(error.localizedDescription)")
          }
          if rejected.item.progressionData != nil,
            case .badRequest(let message, _, _, _) = rejected.error,
            message.lowercased().contains("epub extension not found")
          {
            await MainActor.run {
              ErrorManager.shared.alert(
                error: AppErrorType.operationFailed(
                  message: String(
                    localized: "error.epubExtensionNotFound",
                    defaultValue:
                      "Failed to sync reading progress. This book may need to be re-analyzed on the server.")))
            }
          }
          ignoredNonRetryableCount += 1
        }
      } else {
        logger.info(
          "⏸️ Kept \(rejectedItems.count) rejected pending item(s) queued: the server doesn't answer"
        )
        failureCount += rejectedItems.count
      }
    }

    // Batch sync books and series after individual progress items are processed.
    // Stale-skipped books are also refreshed so the local cache catches up to the
    // server's authoritative state (the local cache holds the value written on this
    // device before the pending was discarded).
    var seriesIdsToRefresh = Set<String>()
    let booksToRefresh = completedBookIds.union(staleSkippedBookIds)
    for bookId in booksToRefresh {
      guard !Task.isCancelled, session.isActive else { return }
      let isStaleSkip = staleSkippedBookIds.contains(bookId)
      logger.debug(
        "🔄 Refreshing book after progress sync: book=\(bookId), reason=\(isStaleSkip ? "stale-skip" : "completed")"
      )
      if let book = try? await SyncService.syncBook(
        bookId: bookId, session: session, deletesMissingItem: false)
      {
        seriesIdsToRefresh.insert(book.seriesId)
      }
    }

    for seriesId in seriesIdsToRefresh {
      guard !Task.isCancelled, session.isActive else { return }
      logger.debug("🔄 Refreshing series after progress sync: series=\(seriesId)")
      _ = try? await SyncService.syncSeriesDetail(
        seriesId: seriesId, session: session, deletesMissingItem: false)
    }

    if successCount > 0 {
      logger.info("✅ Successfully synced \(successCount) progress items")
      if failureCount == 0, showsNotifications {
        await ErrorManager.shared.notify(
          message: String(localized: "notification.progressSyncCompleted"))
      }
    }

    if ignoredConflictCount > 0 {
      logger.info("⏭️ Ignored \(ignoredConflictCount) progress conflicts (409)")
    }

    if ignoredNonRetryableCount > 0 {
      logger.info("⏭️ Ignored \(ignoredNonRetryableCount) non-retryable progress errors (4xx)")
    }

    if skippedStaleCount > 0 {
      logger.info(
        "⏭️ Skipped \(skippedStaleCount) stale pending items (server had a newer write than the queued pending)"
      )
    }

    if failureCount > 0 {
      logger.warning("⚠️ Failed to sync \(failureCount) progress items, will retry later")
      if showsNotifications {
        await ErrorManager.shared.notify(message: String(localized: "notification.progressSyncFailed"))
      }
    }
  }

  private func resumeStateWaiters() {
    let waiters = stateWaiters
    stateWaiters.removeAll()
    for waiter in waiters {
      waiter.resume()
    }
  }

  /// Waits until no manual read-status change is running, then returns the
  /// book's current queued position. Returns nil when it was discarded or
  /// already uploaded while earlier items ran.
  private func livePendingItem(
    bookId: String, session: InstanceSession, database: DatabaseOperator
  ) async -> PendingProgressSummary? {
    while true {
      while manualMutationCount > 0 {
        await withCheckedContinuation { stateWaiters.append($0) }
        guard !Task.isCancelled, session.isActive else { return nil }
      }
      guard
        let item = try? await database.fetchPendingProgress(
          bookId: bookId, instanceId: session.instanceId)
      else { return nil }
      // A manual change may have started during the read; wait for it before uploading.
      if manualMutationCount == 0 { return item }
    }
  }

  private enum ProgressItemSyncOutcome {
    case replayed
    case skippedStale
    /// The freshness lookup failed, so the item stays queued for the next sync.
    case skippedUnverified
  }

  private func syncProgressItem(
    _ item: PendingProgressSummary,
    session: InstanceSession
  ) async throws -> ProgressItemSyncOutcome {
    // Defensive guard against replaying a pending entry that the server has already
    // moved past via some other path (markAsRead from this device, completion via the
    // Komga web UI, completion on another client, etc.). If the server's read-progress
    // was last modified after this pending was queued, the pending is by definition
    // stale — replaying it would silently regress the server's state.
    //
    // This is the first conflict-resolution use of `lastModified` in the codebase. It
    // does not cover every regression path (notably: pending queued *after* a server
    // completion, where the lastModified is older than the pending's createdAt — that
    // case would need intent tracking that we don't have today).
    //
    // Nothing on the server can count as newer than a position queued within the
    // tolerance, so a page turned just now goes out without asking first. Without
    // an answer the item stays queued: the upload may still get through, on another
    // address, and must not regress what this check would have found.
    if item.createdAt.addingTimeInterval(ReadProgress.clockSkewTolerance) < Date() {
      let serverProgress: ReadProgress?
      do {
        serverProgress = try await BookService.getBook(id: item.bookId, session: session).readProgress
      } catch is CancellationError {
        throw CancellationError()
      } catch {
        // A failed lookup says nothing about the position itself: keep it queued rather
        // than letting the upload error handler treat it as a permanent rejection.
        guard session.isActive else { throw CancellationError() }
        logger.info(
          "⏸️ Could not check server progress for book \(item.bookId): \(error.localizedDescription)"
        )
        return .skippedUnverified
      }
      if let serverProgress, serverProgress.supersedesPosition(queuedAt: item.createdAt) {
        logger.info(
          "⏭️ Skipping stale pending for book \(item.bookId): server.lastModified=\(serverProgress.lastModified.ISO8601Format()) is newer than pending.createdAt=\(item.createdAt.ISO8601Format()) (+ \(Int(ReadProgress.clockSkewTolerance))s tolerance)"
        )

        // For EPUB pendings, also refresh the local `epubProgressionRaw` locator from
        // the server. The caller's post-loop `SyncService.syncBook` only refreshes the
        // Book DTO via `applyBook`, which does not touch `epubProgressionRaw` — that
        // field is written only by `updateBookEpubProgression`. Without this extra
        // fetch, the stale local locator would persist after a stale-skip and the
        // next EPUB resume would use it (especially when the user reopens the book
        // offline). Best-effort: failures here are logged but do not fail the skip.
        if item.progressionData != nil {
          do {
            try Task.checkCancellation()
            try session.requireActive()
            let serverProgression = try await BookService.getWebPubProgression(
              bookId: item.bookId, session: session
            )
            if let database = try? await DatabaseOperator.database() {
              await database.updateBookEpubProgression(
                bookId: item.bookId, instanceId: item.instanceId,
                progression: serverProgression
              )
              logger.debug(
                "💾 Refreshed local EPUB progression from server after stale-skip: book=\(item.bookId)"
              )
            }
          } catch is CancellationError {
            throw CancellationError()
          } catch {
            logger.warning(
              "⚠️ Failed to refresh EPUB progression from server after stale-skip for book \(item.bookId): \(error.localizedDescription)"
            )
          }
        }

        return .skippedStale
      }
    }

    // Check if this is EPUB progression or page-based progress
    if let progressionData = item.progressionData {
      logger.debug(
        "📤 Sync EPUB pending progression for book \(item.bookId), payloadBytes=\(progressionData.count)"
      )
      // EPUB progression - decode on MainActor
      let progression = try await MainActor.run {
        try R2ProgressionCodec.makeDecoder().decode(R2Progression.self, from: progressionData)
      }

      try Task.checkCancellation()
      try session.requireActive()
      let uploadProgression = await EpubPageProgressionMapper.shared.snapForUpload(
        progression, bookId: item.bookId)
      try await BookService.updateWebPubProgression(
        bookId: item.bookId,
        progression: uploadProgression,
        session: session
      )
      try session.requireActive()
      try await DatabaseOperator.database().updateBookEpubProgression(
        bookId: item.bookId, instanceId: item.instanceId,
        progression: uploadProgression
      )
      logger.debug("✅ Synced EPUB progression for book \(item.bookId)")

    } else {
      logger.debug(
        "📤 Sync page pending progress for book \(item.bookId), page=\(item.page), completed=\(item.completed)"
      )
      // Page-based progress
      try Task.checkCancellation()
      try await BookService.updatePageReadProgress(
        bookId: item.bookId,
        page: item.page,
        completed: item.completed,
        session: session
      )
      logger.debug("✅ Synced page progress for book \(item.bookId) - page \(item.page)")
    }

    return .replayed
  }
}
