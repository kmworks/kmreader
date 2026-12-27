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
      } while await !isServerAnswering(bypassCache: true)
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

    if await startNextReadingDownload(instanceId: instanceId) {
      return
    }

    // Check if paused
    guard !AppConfig.offlinePaused else { return }
    guard !isProcessingQueue else { return }

    // Only allow one download at a time
    guard activeTasks.isEmpty else { return }

    let backgroundTaskId = await startBackgroundTask()
    defer {
      Task {
        await endBackgroundTask(backgroundTaskId)
      }
    }

    isProcessingQueue = true
    defer { isProcessingQueue = false }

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
  }

  func syncMissingOfflineEpubProgressions(instanceId: String) async {
    let books =
      (try? await DatabaseOperator.database().fetchOfflineEpubBooksMissingProgression(
        instanceId: instanceId
      )) ?? []
    guard !books.isEmpty else { return }

    logger.info(
      "📥 Syncing missing EPUB progression for \(books.count) offline books with non-zero progress"
    )

    var syncedCount = 0
    var failedCount = 0

    for book in books {
      let bookId = book.bookId
      let remoteState = await BookService.fetchRemoteWebPubProgression(bookId: bookId)

      switch remoteState {
      case .available(let progression):
        _ = try? await DatabaseOperator.database().updateBookEpubProgression(
          bookId: bookId,
          instanceId: instanceId,
          progression: progression,
          expectedProgressModified: book.progressModified
        )
        syncedCount += 1
      case .missing:
        _ = try? await DatabaseOperator.database().updateBookEpubProgression(
          bookId: bookId,
          instanceId: instanceId,
          progression: nil,
          expectedProgressModified: book.progressModified
        )
        syncedCount += 1
        logger.info(
          "⏭️ Marked missing remote EPUB progression as handled for offline book \(bookId)"
        )
      case .retryableFailure(let error):
        failedCount += 1
        logger.warning(
          "⚠️ Failed to sync missing EPUB progression for offline book \(bookId): \(error.localizedDescription)"
        )
      case .invalidPayload(let error):
        _ = try? await DatabaseOperator.database().updateBookEpubProgression(
          bookId: bookId,
          instanceId: instanceId,
          progression: nil,
          expectedProgressModified: book.progressModified
        )
        syncedCount += 1
        logger.warning(
          "⏭️ Ignoring non-retryable remote EPUB progression payload for offline book \(bookId): \(error.localizedDescription)"
        )
      }
    }

    if syncedCount > 0 {
    }

    logger.info(
      "✅ Finished syncing missing EPUB progression for offline books: synced=\(syncedCount), failed=\(failedCount)"
    )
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
    guard instanceId == AppConfig.current.instanceId, !AppConfig.current.isLocal else { return .stop }
    guard activeTasks[info.bookId] == nil else { return .started }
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

    logger.info("📥 Enqueue download: \(info.bookId)")
    // Initialize progress (status stays as pending during download)
    await MainActor.run {
      DownloadProgressTracker.shared.startDownload(bookName: info.bookInfo)
      DownloadProgressTracker.shared.updateProgress(bookId: info.bookId, value: 0.0)
    }

    let bookDir = bookDirectory(instanceId: instanceId, bookId: info.bookId)

    #if os(iOS)
      // Use background downloads on iOS for all content kinds.
      return await startBackgroundDownload(instanceId: instanceId, info: info, bookDir: bookDir)
    #else
      // Use in-process downloads on macOS/tvOS
      await startForegroundDownload(instanceId: instanceId, info: info, bookDir: bookDir)
      return .started
    #endif
  }

  /// Suspends in-flight downloads for the outgoing instance without changing
  /// persisted `.pending` statuses, so they resume when switching back.
  func suspendForInstanceSwitch(from instanceId: String) async {
    guard instanceId != LocalInstance.instanceId else { return }
    syncTask?.cancel()
    syncTask = nil
    let suspendedBookIds = Array(activeTasks.keys)
    for bookId in suspendedBookIds {
      removeActiveTask(bookId)
    }
    readingDownloadRequests = readingDownloadRequests.filter { $0.value.instanceId != instanceId }
    readingDownloadRequestOrder.removeAll { readingDownloadRequests[$0] == nil }
    failReadingWaitersForOffline()
    #if os(iOS)
      // Cancel the outgoing transfers and drop their contexts before a rollback can
      // restart the queue, so late callbacks cannot complete the new attempt.
      suspendedBackgroundBookIds.formUnion(suspendedBookIds)
      for bookId in suspendedBookIds {
        clearBackgroundDownloadContext(bookId: bookId)
        await BackgroundDownloadManager.shared.cancelDownloads(forBookId: bookId)
      }
      // Late callbacks from the outgoing instance no longer update or end the activity.
      await LiveActivityManager.shared.endActivity()
    #endif
  }

  func removeActiveTask(_ bookId: String) {
    activeTasks[bookId]?.cancel()
    activeTasks[bookId] = nil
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
