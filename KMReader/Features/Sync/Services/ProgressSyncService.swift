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
  private var activeChanges: [String: Set<ReadStatusTarget>] = [:]
  private var stateWaiters: [CheckedContinuation<Void, Never>] = []

  private init() {}

  func catalogSnapshot(session: InstanceSession) async throws -> CatalogSnapshot {
    let database = try await DatabaseOperator.database()
    while true {
      while activeChanges[session.instanceId] != nil {
        await withCheckedContinuation { stateWaiters.append($0) }
      }
      let snapshot = try await database.catalogSnapshot(session: session)
      if activeChanges[session.instanceId] == nil {
        return snapshot
      }
    }
  }

  /// Admit independent batch changes together, but never overlap the same target or replay.
  func setReadStatus(
    _ target: ReadStatusTarget, completed: Bool, session: InstanceSession,
    legacyMembers: Set<String> = [], send: () async throws -> Void
  ) async throws {
    let instanceId = session.instanceId
    let database = try await DatabaseOperator.database()
    while activeChanges[instanceId]?.contains(where: target.overlaps) == true {
      await withCheckedContinuation { stateWaiters.append($0) }
    }
    activeChanges[instanceId, default: []].insert(target)
    defer {
      activeChanges[instanceId]?.remove(target)
      if activeChanges[instanceId]?.isEmpty == true { activeChanges[instanceId] = nil }
      resumeStateWaiters()
    }
    while inFlightUpload?.instanceId == instanceId {
      await withCheckedContinuation { stateWaiters.append($0) }
    }
    try Task.checkCancellation()
    try session.requireActive()
    try await database.invalidateCatalog(instanceId: instanceId)
    try await send()
    try await database.confirmReadStatus(
      ConfirmedReadStatus(target: target, completed: completed, legacyMembers: legacyMembers), instanceId: instanceId)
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

    do {
      try await database.reconcileReadStatus(instanceId: instanceId)
    } catch {
      logger.error("Failed to reconcile confirmed read status: \(error)")
      await ErrorManager.shared.alert(error: error)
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
    var completedBookIds = Set<String>()
    var staleSkippedBookIds = Set<String>()

    for snapshot in pending {
      guard !Task.isCancelled, session.isActive else { return }
      while activeChanges[instanceId] != nil {
        await withCheckedContinuation { stateWaiters.append($0) }
      }
      guard !Task.isCancelled, session.isActive else { return }
      // Reserve replay before the database hop. A reset cannot start and finish
      // between reading the live row and sending it.
      inFlightUpload = (instanceId, snapshot.bookId)
      defer {
        inFlightUpload = nil
        resumeStateWaiters()
      }
      let item: PendingProgressSummary
      do {
        guard let live = try await database.fetchPendingProgress(bookId: snapshot.bookId, instanceId: instanceId)
        else { continue }
        item = live
      } catch {
        logger.error("Failed to read pending progress: \(error)")
        failureCount += 1
        continue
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
          if let statusCode = apiError.statusCode, (400..<500).contains(statusCode),
            ![401, 408, 429].contains(statusCode)
          {
            logger.info(
              "⏭️ Ignored non-retryable progress error (\(statusCode)) for book \(item.bookId) (pending id=\(item.id))"
            )
            do {
              try await database.deletePendingProgress(matching: item)
            } catch {
              logger.error("Failed to remove rejected progress: \(error.localizedDescription)")
            }
            if item.progressionData != nil,
              case .badRequest(let message, _, _, _) = apiError,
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
            continue
          }
        }
        logger.error(
          "❌ Failed to sync progress for book \(item.bookId) (pending id=\(item.id)): \(error.localizedDescription)"
        )
        failureCount += 1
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
      if let book = try? await SyncService.syncBook(bookId: bookId, session: session) {
        seriesIdsToRefresh.insert(book.seriesId)
      }
    }

    for seriesId in seriesIdsToRefresh {
      guard !Task.isCancelled, session.isActive else { return }
      logger.debug("🔄 Refreshing series after progress sync: series=\(seriesId)")
      _ = try? await SyncService.syncSeriesDetail(seriesId: seriesId, session: session)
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
    let database = try await DatabaseOperator.database()
    let snapshot = try await database.catalogSnapshot(session: session)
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
        // field is written only by `applyEpubProgression`. Without this extra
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
            if try await database.applyEpubProgression(
              bookId: item.bookId, progression: serverProgression, from: snapshot, origin: .replay(item))
            {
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
      do {
        try await database.applyEpubProgression(
          bookId: item.bookId, progression: uploadProgression, from: snapshot, origin: .replay(item))
      } catch {
        logger.warning("Could not cache the uploaded EPUB position: \(error)")
      }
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
