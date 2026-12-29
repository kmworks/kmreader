//
// OfflineManager+Queue.swift
//

import Combine
import Foundation
import OSLog
import UniformTypeIdentifiers

#if os(iOS)
  import UIKit
#endif

/// Queue scheduling, debounce, and instance-switch suspension.
extension OfflineManager {
  /// Trigger the download queue processing in the background.
  /// - Parameter restart: If true, cancels any pending debounce and runs immediately.
  nonisolated func triggerSync(instanceId: String, restart: Bool = false) {
    Task {
      await performDebouncedSync(instanceId: instanceId, restart: restart)
    }
  }

  func performDebouncedSync(instanceId: String, restart: Bool) async {
    // A trigger for an instance that is no longer active must never cancel the
    // active instance's scheduled pass.
    guard instanceId == AppConfig.current.instanceId else { return }
    syncTask?.cancel()

    let currentID = UUID()
    syncTaskID = currentID

    syncTask = Task {
      if !restart {
        try? await Task.sleep(for: .seconds(2))
      }
      await runScheduledSync(id: currentID, instanceId: instanceId)
    }
  }

  /// Keeps the queue waiting while the server only returns errors, for example behind a proxy
  /// that is still up. When the app is offline, coming back online restarts the queue instead.
  func resumeWhenServerAnswers(instanceId: String) {
    syncTask?.cancel()

    let currentID = UUID()
    syncTaskID = currentID

    syncTask = Task {
      repeat {
        try? await Task.sleep(for: .seconds(30))
        guard !Task.isCancelled, instanceId == AppConfig.current.instanceId,
          !AppConfig.isOffline, !AppConfig.offlinePaused
        else { return }
      } while await !isServerAnswering()
      await runScheduledSync(id: currentID, instanceId: instanceId)
    }
  }

  private func runScheduledSync(id: UUID, instanceId: String) async {
    guard !Task.isCancelled else { return }

    // If we are still the current task (didn't get replaced during sleep),
    // we clear the reference so future triggers don't cancel us while we run.
    if syncTaskID == id {
      syncTask = nil
      syncTaskID = nil
    }

    await syncDownloadQueue(instanceId: instanceId)
  }

  func startBackgroundTask() async -> BackgroundTaskID {
    #if os(iOS)
      return await UIApplication.shared.beginBackgroundTask(withName: "OfflineMetadataFetch") {
        // If the task expires, there's not much we can do but log it
      }
    #else
      return 0
    #endif
  }

  func endBackgroundTask(_ identifier: BackgroundTaskID) async {
    #if os(iOS)
      if identifier != .invalid {
        await UIApplication.shared.endBackgroundTask(identifier)
      }
    #endif
  }

  func syncDownloadQueue(instanceId: String) async {
    // A queue triggered for an instance that is no longer active must halt
    // without judging its books against the new instance's roles.
    guard instanceId == AppConfig.current.instanceId, !AppConfig.current.isLocal else { return }

    // Check if offline
    guard !AppConfig.isOffline else {
      failReadingWaitersForOffline()
      return
    }

    // Claim the pass before the first suspension; a trigger that arrives meanwhile
    // (for example activation of a newly switched-to instance) runs once this releases.
    guard !isProcessingQueue else {
      pendingQueueSyncInstanceId = instanceId
      return
    }
    isProcessingQueue = true
    defer {
      isProcessingQueue = false
      if let next = pendingQueueSyncInstanceId {
        pendingQueueSyncInstanceId = nil
        triggerSync(instanceId: next, restart: true)
      }
    }

    if await startNextReadingDownload(instanceId: instanceId) {
      return
    }

    // Check if paused
    guard !AppConfig.offlinePaused else { return }

    // Only allow one download at a time
    guard activeTasks.isEmpty else { return }

    let backgroundTaskId = await startBackgroundTask()
    defer {
      Task {
        await endBackgroundTask(backgroundTaskId)
      }
    }

    // Auto-delete read books if enabled
    if AppConfig.offlineAutoDeleteRead {
      await deleteReadBooks()
    }

    await syncMissingOfflineEpubProgressions(instanceId: instanceId)

    var pending: [Book]
    do {
      pending = try await DatabaseOperator.database().fetchPendingBooks(instanceId: instanceId, limit: 1)
    } catch {
      logger.error("❌ Failed to read the download queue: \(error)")
      return
    }

    var attemptedBookIds = Set<String>()
    while let nextBook = pending.first {
      guard attemptedBookIds.insert(nextBook.id).inserted else {
        logger.error("❌ Download queue made no progress on book \(nextBook.id); stopping")
        return
      }
      // Pausing during the previous book's preparation stops ordinary queue submissions.
      guard !AppConfig.offlinePaused else { return }
      // Proceed to download even if it's read, as it was likely manually requested or reader is opening it.
      switch await startDownload(instanceId: instanceId, info: nextBook.downloadInfo) {
      case .started:
        #if os(iOS)
          // Pausing while the book was being prepared found no transfer to stop.
          if AppConfig.offlinePaused {
            await pauseDownloads()
          }
        #endif
        return
      case .skipped:
        break
      case .stop:
        return
      }
      // Unauthorized or synchronously failed books were marked failed; advance
      // to the next pending book instead of stalling behind them.
      do {
        pending = try await DatabaseOperator.database().fetchPendingBooks(
          instanceId: instanceId, limit: 1)
      } catch {
        logger.error("❌ Failed to read the download queue: \(error)")
        return
      }
    }

    #if os(iOS)
      // Books that finished synchronously (already on disk) started an activity without
      // a background callback to conclude it.
      _ = await concludeDownloadLiveActivityIfDrained(instanceId: instanceId)
    #endif
  }

  func syncMissingOfflineEpubProgressions(instanceId: String) async {
    let session = InstanceSession.current
    guard session.instanceId == instanceId, !session.isLocal else { return }
    do {
      let database = try await DatabaseOperator.database()
      let snapshot = try await ProgressSyncService.shared.catalogSnapshot(session: session)
      let books = try await database.downloadedEpubProgressions(instanceId: instanceId)
      for book in books {
        guard case .unknown = book.cache else { continue }
        try await database.validate(snapshot)
        let remote = await BookService.fetchRemoteWebPubProgression(bookId: book.bookId, session: session)
        let progression: R2Progression?
        switch remote {
        case .available(let value): progression = value
        case .missing: progression = nil
        case .invalidPayload(let error):
          logger.warning("Ignoring invalid offline EPUB progression: \(error)")
          progression = nil
        case .retryableFailure(let error):
          if error is CancellationError { return }
          logger.warning("Could not fetch offline EPUB progression: \(error)")
          continue
        }
        try await database.applyEpubProgression(.fill(book, progression), from: snapshot)
      }
    } catch is CancellationError {
      return
    } catch is CatalogSnapshot.Invalidated {
      // The next queue pass reselects missing positions from the current catalog.
      return
    } catch {
      logger.error("Could not cache offline EPUB progression: \(error)")
    }
  }

  enum DownloadStartOutcome {
    /// A transfer is now running (or already active) for the book.
    case started
    /// The book reached a durable terminal state without starting; advance the queue.
    case skipped
    /// The server doesn't answer or the terminal state could not be saved; stop the queue
    /// instead of running through its books.
    case stop
  }

  func startDownload(
    instanceId: String, info: DownloadInfo
  ) async -> DownloadStartOutcome {
    guard instanceId == AppConfig.current.instanceId, !AppConfig.current.isLocal,
      !suspendingInstanceIds.contains(instanceId)
    else { return .stop }
    // Wait behind any in-flight reset for this instance before registering a
    // preparation, so cleanup never cancels a replacement attempt, then revalidate.
    if let pendingReset = resetTasks[instanceId] {
      await pendingReset.value
      guard instanceId == AppConfig.current.instanceId, !AppConfig.current.isLocal,
        !suspendingInstanceIds.contains(instanceId)
      else { return .stop }
    }
    // Join an in-flight preparation (for example the reader's) and act on its real
    // outcome, so a synchronous completion still advances the caller's queue. One
    // bound to an ended session is replaced instead of consuming this trigger.
    if let existing = preparingTasks[info.bookId] {
      if let existingSession = preparationSessions[info.bookId],
        (try? existingSession.requireLatestActive()) != nil
      {
        return await existing.value
      }
      cancelPreparation(bookId: info.bookId)
    }
    guard activeTasks[info.bookId] == nil else { return .started }
    // Claim the book before any suspension so an instance switch cancels preparation
    // and a concurrent reader request does not prepare the same book twice.
    let session = InstanceSession.current
    let token = UUID()
    let task = Task<DownloadStartOutcome, Never> { [self] in
      await prepareAndStartDownload(instanceId: instanceId, info: info, session: session, token: token)
    }
    preparingTasks[info.bookId] = task
    preparationTokens[info.bookId] = token
    preparationSessions[info.bookId] = session
    let outcome = await task.value
    if preparingTasks[info.bookId] == task {
      preparingTasks[info.bookId] = nil
    }
    if preparationTokens[info.bookId] == token {
      preparationTokens[info.bookId] = nil
      preparationSessions[info.bookId] = nil
    }
    return outcome
  }

  private func prepareAndStartDownload(
    instanceId: String,
    info: DownloadInfo,
    session: InstanceSession,
    token: UUID
  ) async -> DownloadStartOutcome {
    // Wait behind any reset for this instance, then always re-read the persisted
    // status: a queued `.pending` may have been cancelled before this preparation ran.
    // The ownership guard below re-checks after these suspensions.
    if let pendingReset = resetTasks[instanceId] {
      await pendingReset.value
    }
    guard !Task.isCancelled, preparationTokens[info.bookId] == token else { return .stop }
    let settledStatus = await readDownloadStatus(bookId: info.bookId, instanceId: instanceId)
    guard !Task.isCancelled, preparationTokens[info.bookId] == token else { return .stop }
    switch settledStatus {
    case .pending:
      break
    case .some(let status):
      // The reader's priority request was already consumed; settle its waiters too.
      resumeReadingWaiters(
        instanceId: instanceId, bookId: info.bookId,
        waiterIDs: readingWaiterIDs(instanceId: instanceId, bookId: info.bookId), status: status)
      return .skipped
    case nil:
      // Never leave a reader waiting on a read failure.
      releaseCancelledPreparation(instanceId: instanceId, bookId: info.bookId, token: token)
      return .stop
    }
    // A preparation cancelled by a switch or reset may only resume afterwards; never
    // judge the outgoing or reset book against the current state.
    guard !Task.isCancelled, preparationTokens[info.bookId] == token,
      session.instanceId == instanceId, !session.isLocal,
      instanceId == AppConfig.current.instanceId, (try? session.requireLatestActive()) != nil
    else {
      releaseCancelledPreparation(instanceId: instanceId, bookId: info.bookId, token: token)
      return .stop
    }
    guard canStartDownload(instanceId: instanceId, kind: info.kind) else {
      logger.warning("⛔️ Download blocked by account permissions: \(info.bookId)")
      guard
        await persistDownloadStatus(
          bookId: info.bookId,
          instanceId: instanceId,
          status: .failed(error: permissionError(for: info.kind).localizedDescription)
        )
      else { return .stop }
      await postDownloadProjectionDidChange(bookId: info.bookId, instanceId: instanceId)
      await refreshQueueStatus(instanceId: instanceId)
      return .skipped
    }

    await ensureSeriesRow(instanceId: instanceId, bookId: info.bookId)

    // Metadata lookups above suspended; an instance or credential change meanwhile ends
    // this attempt before any progress is shown, leaving the book pending.
    guard !Task.isCancelled, (try? session.requireLatestActive()) != nil else {
      releaseCancelledPreparation(instanceId: instanceId, bookId: info.bookId, token: token)
      return .stop
    }

    logger.info("📥 Enqueue download: \(info.bookId)")
    // Initialize progress (status stays as pending during download)
    await MainActor.run {
      DownloadProgressTracker.shared.startDownload(bookName: info.bookInfo)
      DownloadProgressTracker.shared.updateProgress(bookId: info.bookId, value: 0.0)
    }

    let bookDir = bookDirectory(instanceId: instanceId, bookId: info.bookId)

    #if os(iOS)
      // Use background downloads on iOS for all content kinds.
      return await startBackgroundDownload(
        instanceId: instanceId, info: info, session: session, token: token, bookDir: bookDir)
    #else
      // Use in-process downloads on macOS/tvOS
      return await startForegroundDownload(
        instanceId: instanceId, info: info, session: session, token: token, bookDir: bookDir)
    #endif
  }

  /// Suspends in-flight downloads for the outgoing instance without changing
  /// persisted `.pending` statuses, so they resume when switching back.
  func suspendForInstanceSwitch(from instanceId: String) async {
    guard instanceId != LocalInstance.instanceId else { return }
    // Serialize teardowns: a login right after logout must wait for the previous
    // suspension's background cancellations rather than race them.
    let previous = instanceSuspensionTask
    let task = Task { [self] in
      await previous?.value
      await performInstanceSwitchSuspension(from: instanceId)
    }
    instanceSuspensionTask = task
    await task.value
    if instanceSuspensionTask == task {
      instanceSuspensionTask = nil
    }
  }

  private func performInstanceSwitchSuspension(from instanceId: String) async {
    // Block new preparations and resets for the outgoing instance from acquiring live
    // ownership, revoke existing ownership first, then drain the reset chain.
    suspendingInstanceIds.insert(instanceId)
    defer { suspendingInstanceIds.remove(instanceId) }
    syncTask?.cancel()
    syncTask = nil
    pendingQueueSyncInstanceId = nil
    // Snapshot before clearing anything: a book in background submission is both
    // preparing and active, and its transfers must still be cancelled below.
    let preparingBookIds = Array(preparingTasks.keys)
    let suspendedBookIds = Array(Set(activeTasks.keys).union(preparingBookIds))
    for bookId in preparingBookIds {
      cancelPreparation(bookId: bookId)
    }
    for bookId in suspendedBookIds {
      removeActiveTask(bookId)
      #if os(iOS)
        clearBackgroundDownloadContext(bookId: bookId)
      #endif
    }
    #if os(iOS)
      // Revoke background transfer tracking before draining resets, so a queued reset
      // cannot delete a directory while a transfer is still authorized to publish.
      suspendedBackgroundBookIds.formUnion(suspendedBookIds)
      for bookId in suspendedBookIds {
        await BackgroundDownloadManager.shared.cancelDownloads(forBookId: bookId)
      }
      await BackgroundDownloadManager.shared.cancelRestoredDownloads(forInstanceId: instanceId)
    #endif
    // Drain resets admitted before teardown. Clear each awaited tail here so the loop
    // never spins on a completed task whose caller still needs the actor to clear it.
    while let pendingReset = resetTasks[instanceId] {
      await pendingReset.value
      if resetTasks[instanceId] == pendingReset {
        resetTasks[instanceId] = nil
      }
    }
    readingDownloadRequests = readingDownloadRequests.filter { $0.value.instanceId != instanceId }
    readingDownloadRequestOrder.removeAll { readingDownloadRequests[$0] == nil }
    failReadingWaitersForOffline()
    #if os(iOS)
      // Late callbacks from the outgoing instance no longer update or end the activity.
      await LiveActivityManager.shared.endActivity()
    #endif
  }

  /// Releases progress and reader waiters for a preparation that ended while its book
  /// stays pending, if this attempt still owns the book.
  func releaseCancelledPreparation(instanceId: String, bookId: String, token: UUID) {
    guard preparationTokens[bookId] == token else { return }
    removeActiveTask(bookId)
    resumeReadingWaiters(
      instanceId: instanceId, bookId: bookId,
      status: .failed(error: AppErrorType.networkUnavailable.localizedDescription))
  }

  /// Cancels an in-flight preparation and revokes its ownership, so its late
  /// continuations cannot submit transfers, finalize, or overwrite a newer status.
  func cancelPreparation(bookId: String) {
    preparingTasks[bookId]?.cancel()
    preparingTasks[bookId] = nil
    preparationTokens[bookId] = nil
    preparationSessions[bookId] = nil
  }

  /// Whether `token` is still the live owner of `bookId`'s active transfer.
  func ownsActiveTask(bookId: String, token: UUID?) -> Bool {
    guard let token else { return false }
    return activeTaskTokens[bookId] == token
  }

  func removeActiveTask(_ bookId: String) {
    activeTasks[bookId]?.cancel()
    activeTasks[bookId] = nil
    activeTaskTokens[bookId] = nil
    let isQueueEmpty = activeTasks.isEmpty
    logger.info("🧹 Cleared active task for book: \(bookId)")
    Task { @MainActor in
      DownloadProgressTracker.shared.clearProgress(bookId: bookId)
      if isQueueEmpty {
        DownloadProgressTracker.shared.finishDownload()
      }
    }
  }
}
