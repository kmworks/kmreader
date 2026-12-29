//
// OfflineManager+BackgroundTransfers.swift
//

import Combine
import Foundation
import OSLog
import UniformTypeIdentifiers

#if os(iOS)
  import UIKit
#endif

#if os(iOS)
  /// Background URLSession transfers, completion callbacks, and Live Activity updates.
  extension OfflineManager {
    func startBackgroundDownload(
      instanceId: String,
      info: DownloadInfo,
      session: InstanceSession,
      token: UUID,
      bookDir: URL
    ) async -> DownloadStartOutcome {
      logger.info("⬇️ Starting background download for book: \(info.bookInfo) (\(info.bookId))")

      // iOS keeps transfers running while the app is gone, but nothing here tracks
      // tasks restored from a previous launch. Live transfers are never touched.
      await BackgroundDownloadManager.shared.cancelRestoredDownloads(
        instanceId: instanceId, bookId: info.bookId)

      do {
        await startDownloadLiveActivity(
          instanceId: instanceId, seriesTitle: info.seriesTitle, bookInfo: info.bookInfo)

        switch info.kind {
        case .epubWebPub:
          try await savePageMetadataFromServer(
            instanceId: instanceId, bookId: info.bookId, session: session, bookDir: bookDir)
          let webPubManifest = try await BookService.getBookWebPubManifest(
            bookId: info.bookId, session: session)
          try? await DatabaseOperator.database().updateBookWebPubManifest(
            bookId: info.bookId,
            instanceId: instanceId,
            manifest: webPubManifest
          )
          try BookStorageLayout.writeWebPubManifestSidecar(webPubManifest, to: bookDir)
          return try await scheduleBackgroundEpubDownload(
            instanceId: instanceId, info: info, session: session, token: token, bookDir: bookDir)
        case .epubDivina:
          let manifest = try await BookService.getBookManifest(id: info.bookId, session: session)
          await saveDivinaManifestTOC(instanceId: instanceId, bookId: info.bookId, manifest: manifest)
          try await savePageMetadataFromServer(
            instanceId: instanceId, bookId: info.bookId, session: session, bookDir: bookDir)
          return try await scheduleBackgroundEpubDownload(
            instanceId: instanceId, info: info, session: session, token: token, bookDir: bookDir)
        case .pdf:
          try await savePageMetadataFromServer(instanceId: instanceId, bookId: info.bookId, session: session)
          return try await scheduleBackgroundPdfDownload(
            instanceId: instanceId, info: info, session: session, token: token, bookDir: bookDir)
        case .archiveImages(let format):
          try await savePageMetadataFromServer(
            instanceId: instanceId, bookId: info.bookId, session: session, bookDir: bookDir)
          return try await scheduleBackgroundImageArchiveDownload(
            instanceId: instanceId, info: info, format: format, session: session, token: token,
            bookDir: bookDir)
        case .pages:
          let pages = try await savePageMetadataFromServer(
            instanceId: instanceId, bookId: info.bookId, session: session, bookDir: bookDir)
          await saveDivinaManifestTOCFromServerIfAvailable(
            instanceId: instanceId, bookId: info.bookId, session: session)
          return try await scheduleBackgroundPageDownloads(
            instanceId: instanceId, info: info, session: session, token: token, bookDir: bookDir,
            pages: pages)
        }
      } catch {
        // Only the attempt that still owns the book may clear its state; a cancelled
        // preparation that lost ownership to a replacement leaves everything alone.
        guard preparationTokens[info.bookId] == token else { return .stop }
        // An instance, endpoint, or credential change ended this preparation. The book
        // stays pending for the next activation; release its progress and reader waiters.
        if error is CancellationError || (try? session.requireLatestActive()) == nil {
          clearBackgroundDownloadContext(bookId: info.bookId)
          releaseCancelledPreparation(instanceId: instanceId, bookId: info.bookId, token: token)
          _ = await concludeDownloadLiveActivityIfDrained(instanceId: instanceId)
          return .stop
        }
        await BackgroundDownloadManager.shared.cancelDownloads(forBookId: info.bookId)
        guard preparationTokens[info.bookId] == token else { return .stop }
        clearBackgroundDownloadContext(bookId: info.bookId)

        let outcome = await failureOutcome(after: error, instanceId: instanceId, bookId: info.bookId)
        // The server probe suspended; a switch or cancellation meanwhile owns the book now.
        guard preparationTokens[info.bookId] == token else { return .stop }
        if outcome == .keepPending {
          await keepPending(bookId: info.bookId, instanceId: instanceId, after: error)
          return .stop
        }
        if outcome == .remove {
          logger.info(
            "🧹 Book \(info.bookId) no longer exists on server; removing local record"
          )
          let removed = await removeBookAfterPermanentNotFound(
            bookId: info.bookId, instanceId: instanceId)
          return removed ? .skipped : .stop
        }
        logger.error("❌ Failed to start background download for \(info.bookId): \(error)")
        removeActiveTask(info.bookId)
        removeBookDirectoryIfEmpty(instanceId: instanceId, bookId: info.bookId)
        guard
          await persistDownloadStatus(
            bookId: info.bookId,
            instanceId: instanceId,
            status: .failed(error: error.diagnosticDescription)
          )
        else {
          // Stop the queue, but never leave a reader waiting on this book.
          resumeReadingWaiters(
            instanceId: instanceId, bookId: info.bookId,
            status: .failed(error: error.diagnosticDescription))
          return .stop
        }
        await postDownloadProjectionDidChange(bookId: info.bookId, instanceId: instanceId)
        await refreshQueueStatus(instanceId: instanceId)
        return .skipped
      }
    }

    func scheduleBackgroundPageDownloads(
      instanceId: String,
      info: DownloadInfo,
      session: InstanceSession,
      token: UUID,
      bookDir: URL,
      pages: [BookPage]
    ) async throws -> DownloadStartOutcome {
      let totalTaskCount = pages.count
      guard totalTaskCount > 0 else {
        try ensureActiveAttempt(session: session, bookId: info.bookId, token: token)
        await DownloadProgressTracker.shared.updateProgress(bookId: info.bookId, value: 1.0)
        try ensureActiveAttempt(session: session, bookId: info.bookId, token: token)
        // Completed synchronously: the caller's queue loop advances after the
        // durable status write instead of recursing into a busy queue.
        return await finalizeDownload(
          instanceId: instanceId, bookId: info.bookId, bookDir: bookDir, owner: .preparation(token))
          ? .skipped : .stop
      }

      var pagesToDownload: [BookPage] = []

      for page in pages {
        let ext = page.detectedUTType?.preferredFilenameExtension ?? "jpg"
        let destination = bookDir.appendingPathComponent("page-\(page.number).\(ext)")

        if FileManager.default.fileExists(atPath: destination.path) {
          continue
        }
        if await copyCachedPageIfAvailable(
          instanceId: instanceId,
          bookId: info.bookId,
          page: page,
          destination: destination
        ) {
          continue
        }
        pagesToDownload.append(page)
      }

      let completedTaskCount = totalTaskCount - pagesToDownload.count
      if pagesToDownload.isEmpty {
        try ensureActiveAttempt(session: session, bookId: info.bookId, token: token)
        logger.info("✅ All pages already downloaded for book: \(info.bookId)")
        await DownloadProgressTracker.shared.updateProgress(bookId: info.bookId, value: 1.0)
        try ensureActiveAttempt(session: session, bookId: info.bookId, token: token)
        return await finalizeDownload(
          instanceId: instanceId, bookId: info.bookId, bookDir: bookDir, owner: .preparation(token))
          ? .skipped : .stop
      }

      try ensureActiveAttempt(session: session, bookId: info.bookId, token: token)
      let attemptID = await BackgroundDownloadManager.shared.beginAttempt(forBookId: info.bookId)
      _ = try ensureActiveAttempt(session: session, bookId: info.bookId, token: token)
      registerBackgroundDownloadContext(
        bookId: info.bookId,
        instanceId: instanceId,
        attemptID: attemptID,
        seriesTitle: info.seriesTitle,
        bookInfo: info.bookInfo,
        kind: info.kind,
        totalTasks: totalTaskCount,
        completedTasks: completedTaskCount
      )

      if completedTaskCount > 0 {
        let initialProgress = Double(completedTaskCount) / Double(totalTaskCount)
        await DownloadProgressTracker.shared.updateProgress(bookId: info.bookId, value: initialProgress)
        await updateDownloadLiveActivity(
          instanceId: instanceId,
          seriesTitle: info.seriesTitle,
          bookInfo: info.bookInfo,
          progress: initialProgress
        )
      }

      for page in pagesToDownload {
        // Pausing or an early failed file ended this attempt; whoever ended it owns the queue.
        guard backgroundDownloadAttemptIDs[info.bookId] == attemptID else { return .stop }
        let ext = page.detectedUTType?.preferredFilenameExtension ?? "jpg"
        let destinationPath = bookDir.appendingPathComponent("page-\(page.number).\(ext)").path

        await BackgroundDownloadManager.shared.downloadPage(
          bookId: info.bookId,
          session: session,
          attemptID: attemptID,
          pageNumber: page.number,
          path: "/api/v1/books/\(info.bookId)/pages/\(page.number)",
          destinationPath: destinationPath
        )
      }
      return .started
    }

    func scheduleBackgroundPdfDownload(
      instanceId: String,
      info: DownloadInfo,
      session: InstanceSession,
      token: UUID,
      bookDir: URL
    ) async throws -> DownloadStartOutcome {
      let destinationURL = bookDir.appendingPathComponent(BookStorageLayout.pdfFileName)
      if FileManager.default.fileExists(atPath: destinationURL.path) {
        try ensureActiveAttempt(session: session, bookId: info.bookId, token: token)
        logger.info("✅ Background PDF already exists for book: \(info.bookId)")
        await DownloadProgressTracker.shared.updateProgress(bookId: info.bookId, value: 1.0)
        try ensureActiveAttempt(session: session, bookId: info.bookId, token: token)
        return await finalizeDownload(
          instanceId: instanceId, bookId: info.bookId, bookDir: bookDir, owner: .preparation(token))
          ? .skipped : .stop
      }

      try ensureActiveAttempt(session: session, bookId: info.bookId, token: token)
      let attemptID = await BackgroundDownloadManager.shared.beginAttempt(forBookId: info.bookId)
      _ = try ensureActiveAttempt(session: session, bookId: info.bookId, token: token)
      registerBackgroundDownloadContext(
        bookId: info.bookId,
        instanceId: instanceId,
        attemptID: attemptID,
        seriesTitle: info.seriesTitle,
        bookInfo: info.bookInfo,
        kind: info.kind,
        totalTasks: 1,
        completedTasks: 0
      )

      await BackgroundDownloadManager.shared.downloadFile(
        bookId: info.bookId,
        session: session,
        attemptID: attemptID,
        path: "/api/v1/books/\(info.bookId)/file",
        destinationPath: destinationURL.path,
        reportByteProgress: true
      )
      return backgroundDownloadAttemptIDs[info.bookId] == attemptID ? .started : .stop
    }

    func scheduleBackgroundImageArchiveDownload(
      instanceId: String,
      info: DownloadInfo,
      format: DownloadedImageArchiveFormat,
      session: InstanceSession,
      token: UUID,
      bookDir: URL
    ) async throws -> DownloadStartOutcome {
      let destinationURL = bookDir.appendingPathComponent(format.fileName)
      if FileManager.default.fileExists(atPath: destinationURL.path) {
        do {
          try await finalizeExistingImageArchiveFile(info: info, bookDir: bookDir)
        } catch {
          // Like a corrupt cached EPUB, discard an invalid archive so retries fetch a
          // fresh copy instead of failing validation on the same file forever.
          try ensureActiveAttempt(session: session, bookId: info.bookId, token: token)
          logger.warning(
            "⚠️ Existing image archive failed validation, removing and redownloading: \(info.bookId): \(error.diagnosticDescription)"
          )
          // Propagate a removal failure so the corrupt file is never finalized below.
          try FileManager.default.removeItem(at: destinationURL)
        }
      }
      if FileManager.default.fileExists(atPath: destinationURL.path) {
        try ensureActiveAttempt(session: session, bookId: info.bookId, token: token)
        logger.info("✅ Background image archive already exists for book: \(info.bookId)")
        await DownloadProgressTracker.shared.updateProgress(bookId: info.bookId, value: 1.0)
        try ensureActiveAttempt(session: session, bookId: info.bookId, token: token)
        return await finalizeDownload(
          instanceId: instanceId, bookId: info.bookId, bookDir: bookDir, owner: .preparation(token))
          ? .skipped : .stop
      }

      try ensureActiveAttempt(session: session, bookId: info.bookId, token: token)
      let attemptID = await BackgroundDownloadManager.shared.beginAttempt(forBookId: info.bookId)
      _ = try ensureActiveAttempt(session: session, bookId: info.bookId, token: token)
      registerBackgroundDownloadContext(
        bookId: info.bookId,
        instanceId: instanceId,
        attemptID: attemptID,
        seriesTitle: info.seriesTitle,
        bookInfo: info.bookInfo,
        kind: info.kind,
        totalTasks: 1,
        completedTasks: 0
      )

      await BackgroundDownloadManager.shared.downloadFile(
        bookId: info.bookId,
        session: session,
        attemptID: attemptID,
        path: "/api/v1/books/\(info.bookId)/file",
        destinationPath: destinationURL.path,
        reportByteProgress: true
      )
      return backgroundDownloadAttemptIDs[info.bookId] == attemptID ? .started : .stop
    }

    func scheduleBackgroundEpubDownload(
      instanceId: String,
      info: DownloadInfo,
      session: InstanceSession,
      token: UUID,
      bookDir: URL
    ) async throws -> DownloadStartOutcome {
      let destinationURL = bookDir.appendingPathComponent(BookStorageLayout.epubFileName)
      if FileManager.default.fileExists(atPath: destinationURL.path) {
        do {
          try await BookContentStore.shared.validateEpubArchiveFile(destinationURL, bookId: info.bookId)
        } catch {
          try ensureActiveAttempt(session: session, bookId: info.bookId, token: token)
          logger.warning(
            "⚠️ Existing EPUB failed validation, removing and redownloading: \(info.bookId): \(error.diagnosticDescription)"
          )
          // Propagate a removal failure so the corrupt file is never finalized below.
          try FileManager.default.removeItem(at: destinationURL)
        }
      }
      if FileManager.default.fileExists(atPath: destinationURL.path) {
        try ensureActiveAttempt(session: session, bookId: info.bookId, token: token)
        logger.info("✅ Background EPUB already exists for book: \(info.bookId)")
        await DownloadProgressTracker.shared.updateProgress(bookId: info.bookId, value: 1.0)
        try ensureActiveAttempt(session: session, bookId: info.bookId, token: token)
        return await finalizeDownload(
          instanceId: instanceId, bookId: info.bookId, bookDir: bookDir, owner: .preparation(token))
          ? .skipped : .stop
      }

      try ensureActiveAttempt(session: session, bookId: info.bookId, token: token)
      let attemptID = await BackgroundDownloadManager.shared.beginAttempt(forBookId: info.bookId)
      _ = try ensureActiveAttempt(session: session, bookId: info.bookId, token: token)
      registerBackgroundDownloadContext(
        bookId: info.bookId,
        instanceId: instanceId,
        attemptID: attemptID,
        seriesTitle: info.seriesTitle,
        bookInfo: info.bookInfo,
        kind: info.kind,
        totalTasks: 1,
        completedTasks: 0
      )

      await BackgroundDownloadManager.shared.downloadEpub(
        bookId: info.bookId,
        session: session,
        attemptID: attemptID,
        path: "/api/v1/books/\(info.bookId)/file",
        destinationPath: destinationURL.path
      )
      return backgroundDownloadAttemptIDs[info.bookId] == attemptID ? .started : .stop
    }

    /// Preparation suspends on metadata, cache, and actor hops; only the attempt that
    /// still owns the book on a live session may finalize or submit transfers.
    @discardableResult
    private func ensureActiveAttempt(
      session: InstanceSession, bookId: String, token: UUID
    ) throws -> InstanceSession {
      try Task.checkCancellation()
      guard preparationTokens[bookId] == token else { throw CancellationError() }
      let active = try session.requireLatestActive()
      guard !active.isLocal, active.instanceId == AppConfig.current.instanceId else {
        throw CancellationError()
      }
      return active
    }

    func registerBackgroundDownloadContext(
      bookId: String,
      instanceId: String,
      attemptID: UUID,
      seriesTitle: String?,
      bookInfo: String,
      kind: DownloadContentKind,
      totalTasks: Int,
      completedTasks: Int
    ) {
      backgroundDownloadInfo[bookId] = (
        instanceId: instanceId,
        seriesTitle: seriesTitle,
        bookInfo: bookInfo,
        kind: kind
      )
      backgroundDownloadAttemptIDs[bookId] = attemptID
      activeTaskTokens[bookId] = attemptID
      suspendedBackgroundBookIds.remove(bookId)
      backgroundDownloadTotalTasks[bookId] = totalTasks
      backgroundDownloadCompletedTasks[bookId] = min(max(completedTasks, 0), totalTasks)

      activeTasks[bookId] = Task {
        // Keep a placeholder task so queue state remains "active" until background callbacks finish.
        try? await Task.sleep(nanoseconds: UInt64.max)
      }
    }

    func clearBackgroundDownloadContext(bookId: String) {
      backgroundDownloadInfo.removeValue(forKey: bookId)
      backgroundDownloadAttemptIDs.removeValue(forKey: bookId)
      backgroundDownloadTotalTasks.removeValue(forKey: bookId)
      backgroundDownloadCompletedTasks.removeValue(forKey: bookId)
      backgroundDownloadFinalizingBooks.remove(bookId)
      liveActivityProgressSnapshots.removeValue(forKey: bookId)
    }

    /// Stops all running transfers; their books stay queued. A book whose files have all
    /// arrived still finishes, and so does one that a reader waits for.
    func pauseDownloads() async {
      await BackgroundDownloadManager.shared.cancelAllDownloads()
      for (bookId, info) in backgroundDownloadInfo
      where !backgroundDownloadFinalizingBooks.contains(bookId) {
        await releaseAsPending(
          bookId: bookId, instanceId: info.instanceId, readerStatus: .pending)
      }
      // Schedule rather than sync inline: a caller inside syncDownloadQueue still owns
      // isProcessingQueue until it returns, and a resume during cancellation may have been
      // skipped while transfers were still active.
      triggerSync(instanceId: AppConfig.current.instanceId, restart: true)
    }

    func updateDownloadLiveActivityProgress(
      bookId: String,
      receivedBytes: Int64,
      expectedBytes: Int64?
    ) async {
      guard let expectedBytes, expectedBytes > 0 else { return }
      let progress = Double(receivedBytes) / Double(expectedBytes)
      await updateDownloadLiveActivityProgress(bookId: bookId, progress: progress)
    }

    func updateDownloadLiveActivityProgress(
      bookId: String,
      progress: Double,
      bookInfoOverride: String? = nil
    ) async {
      let clampedProgress = min(max(progress, 0), 1)
      guard shouldUpdateLiveActivityProgress(bookId: bookId, progress: clampedProgress) else {
        return
      }

      let activityInfo: (instanceId: String, seriesTitle: String?, bookInfo: String)?
      if let entry = foregroundDownloadInfoByBookId[bookId] {
        activityInfo = (
          instanceId: entry.instanceId,
          seriesTitle: entry.info.seriesTitle,
          bookInfo: bookInfoOverride ?? entry.info.bookInfo
        )
      } else if let entry = backgroundDownloadInfo[bookId] {
        activityInfo = (
          instanceId: entry.instanceId,
          seriesTitle: entry.seriesTitle,
          bookInfo: bookInfoOverride ?? entry.bookInfo
        )
      } else {
        return
      }

      guard let activityInfo else { return }
      await updateDownloadLiveActivity(
        instanceId: activityInfo.instanceId,
        seriesTitle: activityInfo.seriesTitle,
        bookInfo: activityInfo.bookInfo,
        progress: clampedProgress
      )
    }

    func shouldUpdateLiveActivityProgress(bookId: String, progress: Double) -> Bool {
      let now = Date()
      let isTerminalValue = progress <= 0 || progress >= 1

      guard let snapshot = liveActivityProgressSnapshots[bookId] else {
        liveActivityProgressSnapshots[bookId] = (progress: progress, updatedAt: now)
        return true
      }

      let hasMeaningfulDelta = abs(snapshot.progress - progress) >= 0.01
      let isDue = now.timeIntervalSince(snapshot.updatedAt) >= 0.5
      guard isTerminalValue || hasMeaningfulDelta || isDue else {
        return false
      }

      liveActivityProgressSnapshots[bookId] = (progress: progress, updatedAt: now)
      return true
    }

    func updateDownloadLiveActivityProcessing(
      bookId: String,
      instanceId: String,
      seriesTitle: String?,
      kind: DownloadContentKind
    ) async {
      liveActivityProgressSnapshots.removeValue(forKey: bookId)
      await updateDownloadLiveActivity(
        instanceId: instanceId,
        seriesTitle: seriesTitle,
        bookInfo: postDownloadTitle(for: kind),
        progress: 1.0
      )
    }

    func finishForegroundLiveActivity(bookId: String, instanceId: String) async {
      foregroundDownloadInfoByBookId.removeValue(forKey: bookId)
      liveActivityProgressSnapshots.removeValue(forKey: bookId)

      guard let queue = await concludeDownloadLiveActivityIfDrained(instanceId: instanceId) else {
        return
      }

      let candidate = foregroundDownloadInfoByBookId.values.first { $0.instanceId == instanceId }?.info
      let seriesTitle: String?
      let bookInfo: String
      if let candidate {
        seriesTitle = candidate.seriesTitle
        bookInfo = candidate.bookInfo
      } else {
        seriesTitle = String(localized: "Offline")
        bookInfo = String(localized: "Downloading")
      }
      await LiveActivityManager.shared.updateActivity(
        seriesTitle: seriesTitle,
        bookInfo: bookInfo,
        progress: candidate == nil ? 1.0 : 0.0,
        pendingCount: queue.pendingCount,
        failedCount: queue.failedCount
      )
    }

    func startDownloadLiveActivity(
      instanceId: String,
      seriesTitle: String?,
      bookInfo: String
    ) async {
      guard let queue = await liveActivityQueue(instanceId: instanceId) else { return }
      await LiveActivityManager.shared.startActivity(
        seriesTitle: seriesTitle,
        bookInfo: bookInfo,
        totalBooks: queue.pendingCount + 1,
        pendingCount: queue.pendingCount,
        failedCount: queue.failedCount
      )
    }

    func updateDownloadLiveActivity(
      instanceId: String,
      seriesTitle: String?,
      bookInfo: String,
      progress: Double
    ) async {
      guard let queue = await liveActivityQueue(instanceId: instanceId) else { return }
      await LiveActivityManager.shared.updateActivity(
        seriesTitle: seriesTitle,
        bookInfo: bookInfo,
        progress: progress,
        pendingCount: queue.pendingCount,
        failedCount: queue.failedCount
      )
    }

    /// All activity writes, including completion and failure, belong to the active public instance.
    private func liveActivityQueue(instanceId: String) async -> DownloadQueueSummary? {
      guard let database = await DatabaseOperator.databaseIfConfigured(),
        (try? await database.isServerProtected(instanceId: instanceId)) == false,
        let queue = await readQueueSummary(instanceId: instanceId)
      else { return nil }
      let current = AppConfig.current
      guard AppConfig.isLoggedIn, current.instanceId == instanceId, !current.protected else { return nil }
      return queue
    }

    /// Ends the Live Activity of a queue that waits instead of downloading.
    func endDownloadLiveActivity(instanceId: String) async {
      guard await liveActivityQueue(instanceId: instanceId) != nil else { return }
      await LiveActivityManager.shared.endActivity()
    }

    /// Ends the Live Activity (or leaves a failure summary) once nothing is pending.
    /// Returns the queue while downloads remain; `nil` when it drained or could not
    /// be read, so an unreadable queue never reads as finished.
    func concludeDownloadLiveActivityIfDrained(instanceId: String) async -> DownloadQueueSummary? {
      guard let queue = await liveActivityQueue(instanceId: instanceId) else { return nil }
      guard queue.pendingCount == 0 else { return queue }
      if queue.failedCount > 0 {
        await LiveActivityManager.shared.updateActivity(
          seriesTitle: String(localized: "Offline"),
          bookInfo: String(localized: "Download finished with failures"),
          progress: 1.0,
          pendingCount: 0,
          failedCount: queue.failedCount
        )
      } else {
        await LiveActivityManager.shared.endActivity()
      }
      return nil
    }

    /// Whether a background callback still belongs to the live attempt for this book.
    /// Callbacks from a suspended or replaced attempt are dropped before any recovery
    /// or mutation. A nil `attemptID` comes from a task persisted by an older build and
    /// is accepted only while no newer attempt owns the book.
    func isCurrentBackgroundCallback(bookId: String, attemptID: UUID?) -> Bool {
      if suspendedBackgroundBookIds.contains(bookId) { return false }
      if let current = backgroundDownloadAttemptIDs[bookId] { return current == attemptID }
      return true
    }

    func handleBackgroundDownloadComplete(
      bookId: String, pageNumber: Int?, fileURL: URL, attemptID: UUID? = nil
    ) async {
      guard isCurrentBackgroundCallback(bookId: bookId, attemptID: attemptID) else { return }
      let backgroundTaskId = await startBackgroundTask()
      defer {
        Task {
          await endBackgroundTask(backgroundTaskId)
        }
      }
      // Re-check after the suspension: a switch during it clears the context.
      guard isCurrentBackgroundCallback(bookId: bookId, attemptID: attemptID) else { return }
      _ = pageNumber
      _ = fileURL

      guard let info = backgroundDownloadInfo[bookId],
        let totalTasks = backgroundDownloadTotalTasks[bookId],
        totalTasks > 0
      else {
        if await readDownloadStatus(bookId: bookId, instanceId: AppConfig.current.instanceId) == .downloaded {
          return
        }
        logger.debug("⏭️ Ignore completion callback without active context for book: \(bookId)")
        return
      }

      let completedTasks = min((backgroundDownloadCompletedTasks[bookId] ?? 0) + 1, totalTasks)
      backgroundDownloadCompletedTasks[bookId] = completedTasks
      let progress = Double(completedTasks) / Double(totalTasks)
      await DownloadProgressTracker.shared.updateProgress(bookId: bookId, value: progress)

      await updateDownloadLiveActivity(
        instanceId: info.instanceId,
        seriesTitle: info.seriesTitle,
        bookInfo: info.bookInfo,
        progress: progress
      )

      if completedTasks >= totalTasks {
        await finalizeBackgroundDownloadIfReady(
          bookId: bookId,
          info: info,
          attemptID: attemptID,
          reason: "per-file completion"
        )
      }
    }

    func handleBackgroundDownloadFailed(
      bookId: String, pageNumber: Int?, error: Error, attemptID: UUID? = nil
    ) async {
      guard isCurrentBackgroundCallback(bookId: bookId, attemptID: attemptID) else { return }
      let backgroundTaskId = await startBackgroundTask()
      defer {
        Task {
          await endBackgroundTask(backgroundTaskId)
        }
      }
      // Re-check after the suspension: a switch during it clears the context.
      guard isCurrentBackgroundCallback(bookId: bookId, attemptID: attemptID) else { return }
      _ = pageNumber

      guard let info = backgroundDownloadInfo[bookId] else {
        // Another failed file of this book is already being handled.
        guard activeTasks[bookId] == nil else { return }
        if await readDownloadStatus(bookId: bookId, instanceId: AppConfig.current.instanceId) == .downloaded {
          return
        }
        logger.warning(
          "⚠️ Missing background download context for failed task: \(bookId), recover queue from persisted state"
        )
        clearBackgroundDownloadContext(bookId: bookId)
        removeActiveTask(bookId)
        let instanceId = AppConfig.current.instanceId
        await refreshQueueStatus(instanceId: instanceId)
        await syncDownloadQueue(instanceId: instanceId)
        return
      }

      // The first failed file ends the attempt. Without its context the book's other callbacks
      // are ignored, and its active task keeps the queue from starting it again meanwhile.
      // Require a live attempt: a cancelled book must not be written back as `.failed`.
      guard let attempt = activeTasks[bookId] else { return }
      clearBackgroundDownloadContext(bookId: bookId)
      await BackgroundDownloadManager.shared.cancelDownloads(forBookId: bookId)

      let outcome = await failureOutcome(after: error, instanceId: info.instanceId, bookId: bookId)
      // The book may have been cancelled while the server was asked.
      guard activeTasks[bookId] == attempt else { return }

      if outcome == .keepPending {
        await keepPending(bookId: bookId, instanceId: info.instanceId, after: error)
        return
      }

      if outcome == .remove {
        logger.info("🧹 Book \(bookId) no longer exists on server; removing local record")
        let removed = await removeBookAfterPermanentNotFound(bookId: bookId, instanceId: info.instanceId)
        if removed {
          await syncDownloadQueue(instanceId: info.instanceId)
        }
        return
      }

      // Mark book as failed; on a failed write, stop without advancing the queue but
      // retire the attempt so waiting readers and later retries are not blocked.
      logger.error("❌ Background download failed for \(bookId): \(error)")
      guard
        await persistDownloadStatus(
          bookId: bookId,
          instanceId: info.instanceId,
          status: .failed(error: error.diagnosticDescription)
        )
      else {
        resumeReadingWaiters(
          instanceId: info.instanceId, bookId: bookId,
          status: .failed(error: error.diagnosticDescription))
        if activeTasks[bookId] == attempt {
          removeActiveTask(bookId)
        }
        return
      }
      await postDownloadProjectionDidChange(bookId: bookId, instanceId: info.instanceId)
      await refreshQueueStatus(instanceId: info.instanceId)

      removeActiveTask(bookId)
      removeBookDirectoryIfEmpty(instanceId: info.instanceId, bookId: bookId)

      // Update Live Activity or end if no more pending
      if let queue = await concludeDownloadLiveActivityIfDrained(instanceId: info.instanceId) {
        await LiveActivityManager.shared.updateActivity(
          seriesTitle: info.seriesTitle,
          bookInfo: info.bookInfo,
          progress: 1.0,
          pendingCount: queue.pendingCount,
          failedCount: queue.failedCount
        )
      }

      // Trigger next download
      await syncDownloadQueue(instanceId: info.instanceId)
    }

    func handleAllBackgroundDownloadsComplete(bookId: String, attemptID: UUID? = nil) async {
      guard isCurrentBackgroundCallback(bookId: bookId, attemptID: attemptID) else { return }
      let backgroundTaskId = await startBackgroundTask()
      defer {
        Task {
          await endBackgroundTask(backgroundTaskId)
        }
      }

      guard let info = backgroundDownloadInfo[bookId] else {
        if await readDownloadStatus(bookId: bookId, instanceId: AppConfig.current.instanceId) == .downloaded {
          return
        }
        logger.debug("⏭️ Ignore all-complete callback without active context for book: \(bookId)")
        return
      }

      await finalizeBackgroundDownloadIfReady(
        bookId: bookId,
        info: info,
        attemptID: attemptID,
        reason: "all-complete callback"
      )
    }

    func finalizeBackgroundDownloadIfReady(
      bookId: String,
      info: BackgroundDownloadInfo,
      attemptID: UUID? = nil,
      reason: String
    ) async {
      // The context may have been cleared by an instance switch while the caller was
      // suspended; missing counters must not read as a finished download.
      guard isCurrentBackgroundCallback(bookId: bookId, attemptID: attemptID),
        let totalTasks = backgroundDownloadTotalTasks[bookId],
        let completedTasks = backgroundDownloadCompletedTasks[bookId]
      else { return }
      if totalTasks > 0, completedTasks < totalTasks {
        logger.debug(
          "⏳ Defer \(reason): waiting per-file callbacks for book \(bookId), \(completedTasks)/\(totalTasks)"
        )
        return
      }

      if backgroundDownloadFinalizingBooks.contains(bookId) {
        logger.debug(
          "⏭️ Ignore duplicate \(reason) while finalizing book \(bookId), completed=\(completedTasks)/\(totalTasks)"
        )
        return
      }

      backgroundDownloadFinalizingBooks.insert(bookId)
      logger.debug(
        "🔒 Claimed background finalize from \(reason) for book \(bookId), completed=\(completedTasks)/\(totalTasks)"
      )
      await updateDownloadLiveActivityProcessing(
        bookId: bookId,
        instanceId: info.instanceId,
        seriesTitle: info.seriesTitle,
        kind: info.kind
      )
      guard ownsActiveTask(bookId: bookId, token: attemptID) else { return }
      await finalizeBackgroundBookDownload(bookId: bookId, info: info, attemptID: attemptID)
    }

    func finalizeBackgroundBookDownload(
      bookId: String,
      info: BackgroundDownloadInfo,
      attemptID: UUID?
    ) async {
      // Validation below suspends; a replacement attempt for the same book ID may take
      // over meanwhile, so every mutation and cleanup is gated on this attempt owning it.
      defer {
        if ownsActiveTask(bookId: bookId, token: attemptID) {
          backgroundDownloadFinalizingBooks.remove(bookId)
        }
      }
      logger.info("✅ Background downloads finished for book: \(bookId)")
      let bookDir = bookDirectory(instanceId: info.instanceId, bookId: bookId)

      func failFinalization(_ message: String, removeBookDir: Bool) async {
        guard ownsActiveTask(bookId: bookId, token: attemptID) else { return }
        logger.error("❌ \(message): \(bookId)")
        // Files are removed only after the terminal status lands. On a failed write,
        // stop without advancing the queue, keep the files, and retire the attempt so
        // waiting readers and later retries are not blocked behind a finished task.
        guard
          await persistDownloadStatus(
            bookId: bookId, instanceId: info.instanceId, status: .failed(error: message))
        else {
          resumeReadingWaiters(
            instanceId: info.instanceId, bookId: bookId, status: .failed(error: message))
          if ownsActiveTask(bookId: bookId, token: attemptID) {
            clearBackgroundDownloadContext(bookId: bookId)
            removeActiveTask(bookId)
          }
          return
        }
        guard ownsActiveTask(bookId: bookId, token: attemptID) else { return }
        if removeBookDir {
          try? FileManager.default.removeItem(at: bookDir)
        }
        await postDownloadProjectionDidChange(bookId: bookId, instanceId: info.instanceId)
        guard ownsActiveTask(bookId: bookId, token: attemptID) else { return }
        clearBackgroundDownloadContext(bookId: bookId)
        removeActiveTask(bookId)
        if !removeBookDir {
          removeBookDirectoryIfEmpty(instanceId: info.instanceId, bookId: bookId)
        }
        await refreshQueueStatus(instanceId: info.instanceId)
        await syncDownloadQueue(instanceId: info.instanceId)
      }

      let archiveFile = imageArchiveFileURL(for: info.kind, bookDir: bookDir)
      if let archiveFile, FileManager.default.fileExists(atPath: archiveFile.path) {
        do {
          try await finalizeExistingImageArchiveFile(
            info: DownloadInfo(
              bookId: bookId,
              seriesTitle: info.seriesTitle,
              bookInfo: info.bookInfo,
              kind: info.kind
            ),
            bookDir: bookDir
          )
        } catch {
          logger.error(
            "❌ Background archive validation failed for book \(bookId), file=\(archiveFile.lastPathComponent), bookDir=\(bookDir.path), error=\(String(describing: error))"
          )
          await failFinalization(
            "Offline archive download is incomplete. Please retry downloading this book.",
            removeBookDir: true)
          return
        }
        guard ownsActiveTask(bookId: bookId, token: attemptID) else { return }
      }

      // Validate EPUB downloads the same way image archives are validated: a
      // corrupt or non-archive file must fail the download here instead of
      // surfacing later as a reader error.
      let epubFile = bookDir.appendingPathComponent(BookStorageLayout.epubFileName)
      if FileManager.default.fileExists(atPath: epubFile.path) {
        switch info.kind {
        case .epubWebPub, .epubDivina:
          do {
            try await BookContentStore.shared.validateEpubArchiveFile(epubFile, bookId: bookId)
          } catch {
            logger.error(
              "❌ Background EPUB validation failed for book \(bookId), bookDir=\(bookDir.path), error=\(error.diagnosticDescription)"
            )
            await failFinalization(
              "Downloaded EPUB file is corrupt or unreadable. Please retry downloading this book.",
              removeBookDir: true)
            return
          }
          guard ownsActiveTask(bookId: bookId, token: attemptID) else { return }
        default:
          break
        }
      }

      // Keep EPUB files intact until the reader opens them and can show processing UI.
      if !FileManager.default.fileExists(atPath: epubFile.path),
        !hasCompletedOfflineResources(kind: info.kind, bookDir: bookDir)
      {
        switch info.kind {
        case .archiveImages:
          logger.warning(
            "⚠️ Archive and extracted resources are both missing during background finalization for book \(bookId), bookDir=\(bookDir.path)"
          )
          await failFinalization(
            "Offline archive download is incomplete. Please retry downloading this book.",
            removeBookDir: false)
          return
        case .epubWebPub, .epubDivina:
          logger.warning(
            "⚠️ Archive and extracted resources are both missing during background finalization for book \(bookId), bookDir=\(bookDir.path)"
          )
          await failFinalization(
            "Offline EPUB download is incomplete. Please retry downloading this book.",
            removeBookDir: false)
          return
        default:
          break
        }
      }

      // Clears the background context and active task together while this attempt
      // still owns the book.
      let didFinalize = await finalizeDownload(
        instanceId: info.instanceId,
        bookId: bookId,
        bookDir: bookDir,
        owner: attemptID.map(CompletionOwner.transfer) ?? .none
      )
      guard didFinalize else { return }
      logger.info("✅ All background downloads complete for book: \(bookId)")

      _ = await concludeDownloadLiveActivityIfDrained(instanceId: info.instanceId)

      await syncDownloadQueue(instanceId: info.instanceId)
    }
  }

  private func postDownloadTitle(for kind: DownloadContentKind) -> String {
    switch kind {
    case .archiveImages:
      return String(localized: "Validating offline archive...")
    case .epubWebPub, .epubDivina:
      return String(localized: "Finalizing offline EPUB...")
    case .pdf:
      return String(localized: "Finalizing offline PDF...")
    case .pages:
      return String(localized: "Finalizing offline pages...")
    }
  }
#endif
