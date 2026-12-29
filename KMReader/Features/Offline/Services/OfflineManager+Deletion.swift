//
// OfflineManager+Deletion.swift
//

import Combine
import Foundation
import OSLog
import UniformTypeIdentifiers

#if os(iOS)
  import UIKit
#endif

/// Book deletions, download cancellations, and undo-staged removals.
extension OfflineManager {
  func toggleDownload(instanceId: String, info: DownloadInfo) async {
    guard instanceId != LocalInstance.instanceId else { return }
    // Toggling a book whose removal is still staged cancels the removal instead.
    if isPendingDeletion(bookId: info.bookId, instanceId: instanceId) {
      await cancelPendingDeletion(forBookId: info.bookId, instanceId: instanceId)
      return
    }
    guard let status = await readDownloadStatus(bookId: info.bookId, instanceId: instanceId) else { return }
    switch status {
    case .downloaded:
      await deleteBookWithUndo(
        instanceId: instanceId, bookId: info.bookId,
        message: String(localized: "notification.book.offlineRemoved"))
    case .pending:
      await cancelDownloadWithUndo(
        instanceId: instanceId, bookId: info.bookId,
        message: String(localized: "notification.book.downloadCancelled"))
    case .notDownloaded, .failed:
      guard canStartDownload(instanceId: instanceId, kind: info.kind) else {
        await MainActor.run {
          ErrorManager.shared.alert(error: permissionError(for: info.kind))
        }
        return
      }
      await cancelPendingDeletion(forBookId: info.bookId, instanceId: instanceId)
      await ensureSeriesRow(instanceId: instanceId, bookId: info.bookId)
      guard
        await persistDownloadStatus(
          bookId: info.bookId,
          instanceId: instanceId,
          status: .pending,
          downloadAt: .now
        )
      else { return }
      await postDownloadProjectionDidChange(bookId: info.bookId, instanceId: instanceId)
      await refreshQueueStatus(instanceId: instanceId)
      await syncDownloadQueue(instanceId: instanceId)
    }
  }

  /// Single-book download entries don't guarantee a local series row, which Offline

  func retryDownload(instanceId: String, bookId: String) async {
    let kind = await DatabaseOperator.databaseIfConfigured()?.fetchBook(id: bookId)?.downloadInfo
      .kind
    guard canStartDownload(instanceId: instanceId, kind: kind) else {
      await MainActor.run {
        ErrorManager.shared.alert(error: permissionError(for: kind))
      }
      return
    }
    await cancelPendingDeletion(forBookId: bookId, instanceId: instanceId)
    await ensureSeriesRow(instanceId: instanceId, bookId: bookId)
    guard
      await persistDownloadStatus(
        bookId: bookId,
        instanceId: instanceId,
        status: .pending,
        downloadAt: .now
      )
    else { return }
    await postDownloadProjectionDidChange(bookId: bookId, instanceId: instanceId)
    await refreshQueueStatus(instanceId: instanceId)
    await syncDownloadQueue(instanceId: instanceId)
  }

  func deleteBook(
    instanceId: String, bookId: String, commit: Bool = true, syncSeriesStatus: Bool = true
  ) async {
    await dropPendingDeletions(forBookIds: [bookId], instanceId: instanceId)
    // cancelDownload writes the status and removes the files only once that
    // write landed; a book the database still lists keeps its files.
    guard
      await cancelDownload(
        bookId: bookId, instanceId: instanceId, commit: false, syncSeriesStatus: syncSeriesStatus)
    else { return }

    if commit {
      await postDownloadProjectionDidChange(bookId: bookId, instanceId: instanceId)
      await refreshQueueStatus(instanceId: instanceId)
    }

    #if os(iOS) || os(macOS)
      SpotlightIndexService.removeBook(bookId: bookId, instanceId: instanceId)
    #endif
  }

  /// Resets `bookIds` to `.notDownloaded` with their series/read-list rollups in one
  /// transaction, then cleans up live transfers, files, and notifications for the
  /// books that actually committed.
  /// `committedIds` is `nil` when the transaction failed and `[]` when nothing was
  /// eligible. Resets for the same instance are serialized so overlapping cleanups
  /// never share ownership of `resettingBookIds`.
  /// `committedIds` is `nil` when the transaction failed and `[]` when nothing was
  /// eligible. Resets for the same instance are serialized so overlapping cleanups
  /// never share ownership of `resettingBookIds`.
  @discardableResult
  private func resetBookDownloads(
    bookIds: [String],
    instanceId: String,
    eligibleStatuses: Set<String>? = nil,
    protectFromRedownload: Bool
  ) async -> BookDownloadResetResult {
    let previous = resetTasks[instanceId]
    var result = BookDownloadResetResult(committedIds: nil, retiredWaiterIDs: [:])
    let task = Task { [self] in
      await previous?.value
      result = await performBookDownloadReset(
        bookIds: bookIds,
        instanceId: instanceId,
        eligibleStatuses: eligibleStatuses,
        protectFromRedownload: protectFromRedownload
      )
    }
    resetTasks[instanceId] = task
    await task.value
    if resetTasks[instanceId] == task {
      resetTasks[instanceId] = nil
    }
    return result
  }

  /// Outcome of a reset, including the readers waiting when live work was retired so
  /// callers resume only those waiters and never a reader that registered later.
  private struct BookDownloadResetResult {
    let committedIds: [String]?
    let retiredWaiterIDs: [String: Set<UUID>]
  }

  private func performBookDownloadReset(
    bookIds: [String],
    instanceId: String,
    eligibleStatuses: Set<String>?,
    protectFromRedownload: Bool
  ) async -> BookDownloadResetResult {
    // A reset admitted while its instance is suspending leaves live ownership to teardown.
    let isActiveInstance =
      instanceId == AppConfig.current.instanceId && !suspendingInstanceIds.contains(instanceId)
    defer {
      // Release only ownership this reset acquired; other instances never touch the set.
      if isActiveInstance {
        resettingBookIds.subtract(bookIds)
      }
    }
    // Retire live preparation/transfer ownership and background context for every
    // target in one actor turn before the transaction, so no late completion or
    // failure callback can write a terminal status for a book being reset.
    var retiredBookIds: [String] = []
    // Snapshot existing waiters for every target so later reconciliation never resumes
    // a reader that registered during cleanup for a replacement attempt.
    var retiredWaiterIDs: [String: Set<UUID>] = [:]
    for bookId in bookIds {
      retiredWaiterIDs[bookId] = readingWaiterIDs(instanceId: instanceId, bookId: bookId)
    }
    if isActiveInstance {
      // Block replacement attempts until this reset finishes cancelling transfers and
      // removing files, so cleanup can never hit a newer download.
      resettingBookIds.formUnion(bookIds)
      for bookId in bookIds {
        let hadLiveWork = preparingTasks[bookId] != nil || activeTasks[bookId] != nil
        cancelPreparation(bookId: bookId)
        removeActiveTask(bookId)
        #if os(iOS)
          clearBackgroundDownloadContext(bookId: bookId)
        #endif
        if hadLiveWork {
          retiredBookIds.append(bookId)
        }
      }
    }

    let committedIds: [String]
    do {
      committedIds = try await DatabaseOperator.database().resetBookDownloads(
        bookIds: bookIds,
        instanceId: instanceId,
        eligibleStatuses: eligibleStatuses,
        flipProtectionToManual: protectFromRedownload
      )
    } catch {
      logger.error("❌ Failed to reset downloads for \(bookIds.count) book(s): \(error)")
      guard !retiredBookIds.isEmpty else {
        return BookDownloadResetResult(committedIds: nil, retiredWaiterIDs: [:])
      }
      // Cancel the revoked attempts' background transfers (keeping their files) before
      // anything restarts, so they cannot publish alongside replacement transfers.
      #if os(iOS)
        for bookId in retiredBookIds {
          await BackgroundDownloadManager.shared.cancelDownloads(forBookId: bookId)
        }
      #endif
      // Rolled-back books still read as pending with their transfers revoked; fail any
      // reader waiting on them so it offers Retry instead of hanging behind a paused queue.
      for bookId in retiredBookIds {
        resumeReadingWaiters(
          instanceId: instanceId, bookId: bookId,
          waiterIDs: retiredWaiterIDs[bookId] ?? [],
          status: .failed(error: String(localized: "Failed to save download status. Please try again.")))
      }
      // Only reschedule when live work was retired: an automatic cleanup with a
      // persistent write failure must not loop.
      triggerSync(instanceId: instanceId, restart: true)
      return BookDownloadResetResult(committedIds: nil, retiredWaiterIDs: retiredWaiterIDs)
    }
    #if os(iOS)
      // Cancel every retired background attempt (including books whose catalog record
      // vanished during Undo) and any transfers restored from a previous launch, before
      // removing files; file removal below stays limited to committed IDs.
      for bookId in Set(retiredBookIds).union(bookIds) {
        if isActiveInstance, retiredBookIds.contains(bookId) {
          await BackgroundDownloadManager.shared.cancelDownloads(forBookId: bookId)
        }
        await BackgroundDownloadManager.shared.cancelRestoredDownloads(
          instanceId: instanceId, bookId: bookId)
      }
    #endif
    for bookId in committedIds {
      removeBookDirectory(instanceId: instanceId, bookId: bookId)
      #if os(iOS) || os(macOS)
        SpotlightIndexService.removeBook(bookId: bookId, instanceId: instanceId)
      #endif
    }
    // A book that persisted `.downloaded` just before revocation was skipped by
    // revalidation and its finalizer returned early; reschedule so the queue moves on.
    if isActiveInstance, committedIds.isEmpty, !retiredBookIds.isEmpty {
      triggerSync(instanceId: instanceId, restart: true)
    }
    return BookDownloadResetResult(committedIds: committedIds, retiredWaiterIDs: retiredWaiterIDs)
  }

  /// Delete the staged books, flipping their active protection sources to manual first
  /// when they must not be re-downloaded by a policy.
  private func performStagedDeletion(
    _ entry: PendingDownloadDeletion, protectFromRedownload: Bool
  ) async {
    let committedIds = await performBookDownloadReset(
      bookIds: entry.bookIds,
      instanceId: entry.instanceId,
      eligibleStatuses: nil,
      protectFromRedownload: protectFromRedownload
    ).committedIds
    if let committedIds, !committedIds.isEmpty {
      await postDownloadProjectionsDidChange(bookIds: committedIds, instanceId: entry.instanceId)
    }
    // Refresh even when nothing reset so rows hidden by staging reappear.
    await refreshQueueStatus(instanceId: entry.instanceId)
  }

  /// Delete all read (completed) downloaded books for the current instance.
  func deleteReadBooks() async {
    let instanceId = AppConfig.current.instanceId
    let readBooks =
      (try? await DatabaseOperator.database().fetchReadBooksEligibleForAutoDelete(
        instanceId: instanceId
      )) ?? []

    if readBooks.isEmpty { return }

    let committedIds = await resetBookDownloads(
      bookIds: readBooks.map(\.id),
      instanceId: instanceId,
      protectFromRedownload: false
    ).committedIds
    if let committedIds, !committedIds.isEmpty {
      await postDownloadProjectionsDidChange(bookIds: committedIds, instanceId: instanceId)
    }
    await refreshQueueStatus(instanceId: instanceId)
  }

  // MARK: - Pending Deletions (Undo)

  /// Book ids staged for deletion on one instance; Offline pages filter these out.
  func pendingDeletionBookIds(instanceId: String) -> Set<String> {
    Set(pendingDeletions.values.lazy.filter { $0.instanceId == instanceId }.flatMap(\.bookIds))
  }

  /// Stage downloaded books for deletion behind an undo toast. The real delete runs
  /// only when the toast settles; undo just drops the staged record.
  func deleteBooksWithUndo(
    instanceId: String, bookIds: [String], message: String
  ) async {
    await stagePendingDeletion(
      instanceId: instanceId, bookIds: bookIds, message: message,
      kind: .manualBooks)
  }

  func deleteAllDownloadedBooksWithUndo(message: String) async {
    let instanceId = AppConfig.current.instanceId
    let books =
      (try? await DatabaseOperator.database().fetchDownloadedBooks(instanceId: instanceId)) ?? []
    guard !books.isEmpty else { return }
    await stagePendingDeletion(
      instanceId: instanceId, bookIds: books.map(\.id),
      message: message, kind: .allDownloaded)
  }

  func deleteReadBooksWithUndo(message: String) async {
    let instanceId = AppConfig.current.instanceId
    let books =
      (try? await DatabaseOperator.database().fetchReadBooksEligibleForAutoDelete(
        instanceId: instanceId
      )) ?? []
    guard !books.isEmpty else { return }
    await stagePendingDeletion(
      instanceId: instanceId, bookIds: books.map(\.id),
      message: message, kind: .readBooks)
  }

  /// Stage a queue-task cancellation (pending/failed download) behind an undo toast.
  func cancelDownloadWithUndo(instanceId: String, bookId: String, message: String) async {
    await stagePendingDeletion(
      instanceId: instanceId, bookIds: [bookId], message: message,
      kind: .cancelDownload)
  }

  /// Stage pending/failed download tasks behind an undo toast, keeping completed downloads.
  func cancelDownloadsWithUndo(
    instanceId: String, bookIds: [String], message: String
  ) async {
    await stagePendingDeletion(
      instanceId: instanceId, bookIds: bookIds, message: message,
      kind: .cancelDownload)
  }

  func cancelSeriesDownloadWithUndo(seriesId: String, instanceId: String, message: String) async {
    guard let database = try? await DatabaseOperator.database() else { return }
    let bookIds = await database.fetchSeriesDownloadTaskBookIds(
      seriesId: seriesId, instanceId: instanceId)
    guard !bookIds.isEmpty else { return }
    await cancelDownloadsWithUndo(
      instanceId: instanceId, bookIds: bookIds, message: message)
  }

  func cancelReadListDownloadWithUndo(readListId: String, instanceId: String, message: String) async {
    guard let database = try? await DatabaseOperator.database() else { return }
    let bookIds = await database.fetchReadListDownloadTaskBookIds(
      readListId: readListId, instanceId: instanceId)
    guard !bookIds.isEmpty else { return }
    await cancelDownloadsWithUndo(
      instanceId: instanceId, bookIds: bookIds, message: message)
  }

  /// Stage a single downloaded book's removal behind an undo toast (plain delete on
  /// commit, mirroring toggle-off semantics — no protection-source flip).
  func deleteBookWithUndo(instanceId: String, bookId: String, message: String) async {
    await stagePendingDeletion(
      instanceId: instanceId, bookIds: [bookId], message: message,
      kind: .singleBook)
  }

  /// Stage a series' downloaded books for removal behind an undo toast.
  func removeSeriesOfflineWithUndo(
    seriesId: String, instanceId: String, readOnly: Bool, message: String
  ) async {
    let bookIds =
      (try? await DatabaseOperator.database().fetchSeriesDownloadedBookIds(
        seriesId: seriesId, instanceId: instanceId, readOnly: readOnly)) ?? []
    guard !bookIds.isEmpty else { return }
    await stagePendingDeletion(
      instanceId: instanceId, bookIds: bookIds, message: message,
      kind: readOnly ? .seriesRead(seriesId: seriesId) : .seriesAll(seriesId: seriesId))
  }

  /// Stage a read list's downloaded books for removal behind an undo toast.
  func removeReadListOfflineWithUndo(
    readListId: String, instanceId: String, readOnly: Bool, message: String
  ) async {
    let bookIds =
      (try? await DatabaseOperator.database().fetchReadListDownloadedBookIds(
        readListId: readListId, instanceId: instanceId, readOnly: readOnly)) ?? []
    guard !bookIds.isEmpty else { return }
    await stagePendingDeletion(
      instanceId: instanceId, bookIds: bookIds, message: message,
      kind: readOnly ? .readListRead(readListId: readListId) : .readListAll(readListId: readListId))
  }

  func stagePendingDeletion(
    instanceId: String, bookIds: [String], message: String,
    kind: PendingDownloadDeletion.CommitKind
  ) async {
    let alreadyStaged = Set(
      pendingDeletions.values.filter { $0.instanceId == instanceId }.flatMap(\.bookIds))
    let bookIds = bookIds.filter { !alreadyStaged.contains($0) }
    guard !bookIds.isEmpty else { return }
    let entryId = UUID()
    pendingDeletions[entryId] = PendingDownloadDeletion(
      id: entryId, instanceId: instanceId, bookIds: bookIds, kind: kind)
    let notificationId = await ErrorManager.shared.notifyUndo(
      message: message,
      commit: { [weak self] in await self?.commitPendingDeletion(id: entryId) },
      cancel: { [weak self] in await self?.cancelStagedDeletion(id: entryId) }
    )
    pendingDeletions[entryId]?.notificationId = notificationId
  }

  /// The toast's Undo drops the staged record; the books were never touched, so the
  /// queue-status bump is only to make the Offline pages reload and un-hide the rows.
  func cancelStagedDeletion(id: UUID) async {
    guard let entry = pendingDeletions.removeValue(forKey: id) else { return }
    await refreshQueueStatus(instanceId: entry.instanceId)
  }

  /// Commits exactly the books captured at staging time: anything downloaded during
  /// the undo window was never staged and must survive.
  func commitPendingDeletion(id: UUID) async {
    guard let instanceId = pendingDeletions[id]?.instanceId else { return }
    // Claim the staged entry inside the serialized reset, after earlier resets finish,
    // so an explicit requeue can supersede or shrink it right up until execution.
    let previous = resetTasks[instanceId]
    let task = Task { [self] in
      await previous?.value
      guard let entry = pendingDeletions.removeValue(forKey: id) else { return }
      await executePendingDeletion(entry)
    }
    resetTasks[instanceId] = task
    await task.value
    if resetTasks[instanceId] == task {
      resetTasks[instanceId] = nil
    }
  }

  private func executePendingDeletion(_ entry: PendingDownloadDeletion) async {
    var preCommitWaiterIDs: [String: Set<UUID>] = [:]
    for bookId in entry.bookIds {
      preCommitWaiterIDs[bookId] = readingWaiterIDs(instanceId: entry.instanceId, bookId: bookId)
    }
    switch entry.kind {
    case .manualBooks, .allDownloaded:
      await performStagedDeletion(entry, protectFromRedownload: true)
    case .readBooks:
      await performStagedDeletion(entry, protectFromRedownload: false)
    case .cancelDownload:
      // Revalidate at commit: a book that finished downloading during the Undo window
      // is kept, not cancelled.
      let result = await performBookDownloadReset(
        bookIds: entry.bookIds,
        instanceId: entry.instanceId,
        eligibleStatuses: ["pending", "downloading", "failed"],
        protectFromRedownload: true
      )
      if let committedIds = result.committedIds, !committedIds.isEmpty {
        // The transaction established `.notDownloaded`; resume only the readers that
        // were waiting when their transfers were retired.
        for bookId in committedIds {
          resumeReadingWaiters(
            instanceId: entry.instanceId, bookId: bookId,
            waiterIDs: result.retiredWaiterIDs[bookId] ?? [], status: .notDownloaded)
        }
        await postDownloadProjectionsDidChange(bookIds: committedIds, instanceId: entry.instanceId)
        triggerSync(instanceId: entry.instanceId)
      }
      await refreshQueueStatus(instanceId: entry.instanceId)
    case .singleBook:
      for bookId in entry.bookIds {
        await deleteBook(instanceId: entry.instanceId, bookId: bookId)
      }
    case .seriesAll(let seriesId):
      guard let database = await DatabaseOperator.databaseIfConfigured() else { return }
      let removed = await database.removeSeriesOffline(
        seriesId: seriesId, instanceId: entry.instanceId, onlyBookIds: Set(entry.bookIds))
      await cleanupCommittedRemovals(bookIds: removed, instanceId: entry.instanceId)
      await notifyCommittedRemoval(bookIds: removed, instanceId: entry.instanceId, readListId: nil)
    case .seriesRead(let seriesId):
      guard let database = await DatabaseOperator.databaseIfConfigured() else { return }
      let removed = await database.removeSeriesReadOffline(
        seriesId: seriesId, instanceId: entry.instanceId, onlyBookIds: Set(entry.bookIds))
      await cleanupCommittedRemovals(bookIds: removed, instanceId: entry.instanceId)
      await notifyCommittedRemoval(bookIds: removed, instanceId: entry.instanceId, readListId: nil)
    case .readListAll(let readListId):
      guard let database = await DatabaseOperator.databaseIfConfigured() else { return }
      let removed = await database.removeReadListOffline(
        readListId: readListId, instanceId: entry.instanceId, onlyBookIds: Set(entry.bookIds))
      await cleanupCommittedRemovals(bookIds: removed, instanceId: entry.instanceId)
      await notifyCommittedRemoval(bookIds: removed, instanceId: entry.instanceId, readListId: readListId)
    case .readListRead(let readListId):
      guard let database = await DatabaseOperator.databaseIfConfigured() else { return }
      let removed = await database.removeReadListReadOffline(
        readListId: readListId, instanceId: entry.instanceId, onlyBookIds: Set(entry.bookIds))
      await cleanupCommittedRemovals(bookIds: removed, instanceId: entry.instanceId)
      await notifyCommittedRemoval(bookIds: removed, instanceId: entry.instanceId, readListId: readListId)
    }

    // Reconcile only the waiters that existed before this commit's mutations; a reader
    // that registered during cleanup belongs to a newer request and keeps waiting.
    for bookId in entry.bookIds {
      let waiterIDs = preCommitWaiterIDs[bookId] ?? []
      guard !waiterIDs.isEmpty else { continue }
      let status =
        (try? await DatabaseOperator.database().findDownloadStatus(
          bookId: bookId, instanceId: entry.instanceId)) ?? nil
        ?? .failed(error: AppErrorType.resourceNotFound(message: "Book not found.").localizedDescription)
      switch status {
      case .downloaded, .failed, .notDownloaded:
        resumeReadingWaiters(
          instanceId: entry.instanceId, bookId: bookId, waiterIDs: waiterIDs, status: status)
      case .pending:
        break
      }
    }
    await refreshQueueStatus(instanceId: entry.instanceId)
  }

  /// Removes a series' downloads and cleans up their transfers and files inside one
  /// serialized reset, so no replacement attempt can slip between commit and cleanup.
  func removeSeriesDownloads(seriesId: String, instanceId: String) async {
    let previous = resetTasks[instanceId]
    let task = Task { [self] in
      await previous?.value
      guard let database = await DatabaseOperator.databaseIfConfigured() else { return }
      let removed = await database.removeSeriesOffline(seriesId: seriesId, instanceId: instanceId)
      await cleanupCommittedRemovals(bookIds: removed, instanceId: instanceId)
      await notifyCommittedRemoval(bookIds: removed, instanceId: instanceId, readListId: nil)
    }
    resetTasks[instanceId] = task
    await task.value
    if resetTasks[instanceId] == task {
      resetTasks[instanceId] = nil
    }
  }

  /// Cleans up live transfers and files for books whose `.notDownloaded` status was
  /// already committed, serialized on the instance's reset chain so a later requeue is
  /// never overwritten. Never rewrites download statuses.
  func finishCommittedDownloadRemoval(
    bookIds: [String], instanceId: String, readListId: String? = nil
  ) async {
    guard !bookIds.isEmpty else { return }
    let previous = resetTasks[instanceId]
    let task = Task { [self] in
      await previous?.value
      await cleanupCommittedRemovals(bookIds: bookIds, instanceId: instanceId)
      await notifyCommittedRemoval(bookIds: bookIds, instanceId: instanceId, readListId: readListId)
    }
    resetTasks[instanceId] = task
    await task.value
    if resetTasks[instanceId] == task {
      resetTasks[instanceId] = nil
    }
  }

  private func notifyCommittedRemoval(
    bookIds: [String], instanceId: String, readListId: String?
  ) async {
    guard !bookIds.isEmpty else { return }
    await ContentProjectionNotifier.postBooksAndSeriesDidChange(
      bookIds: bookIds, instanceId: instanceId, reason: .downloadStatus)
    if let readListId {
      await ContentProjectionNotifier.postReadListDidChange(readListId: readListId)
    }
  }

  /// Caller must already be on the instance's serialized reset chain. Holds
  /// `resettingBookIds` for active-instance targets so no replacement preparation can
  /// register until cleanup finishes.
  private func cleanupCommittedRemovals(bookIds: [String], instanceId: String) async {
    guard !bookIds.isEmpty else { return }
    let isActiveInstance =
      instanceId == AppConfig.current.instanceId && !suspendingInstanceIds.contains(instanceId)
    if isActiveInstance {
      resettingBookIds.formUnion(bookIds)
    }
    defer {
      if isActiveInstance {
        resettingBookIds.subtract(bookIds)
      }
    }
    if isActiveInstance {
      for bookId in bookIds {
        cancelPreparation(bookId: bookId)
        removeActiveTask(bookId)
        #if os(iOS)
          clearBackgroundDownloadContext(bookId: bookId)
        #endif
      }
    }
    for bookId in bookIds {
      #if os(iOS)
        if isActiveInstance {
          await BackgroundDownloadManager.shared.cancelDownloads(forBookId: bookId)
        }
        await BackgroundDownloadManager.shared.cancelRestoredDownloads(
          instanceId: instanceId, bookId: bookId)
      #endif
      removeBookDirectory(instanceId: instanceId, bookId: bookId)
      #if os(iOS) || os(macOS)
        SpotlightIndexService.removeBook(bookId: bookId, instanceId: instanceId)
      #endif
    }
  }

  func isPendingDeletion(bookId: String, instanceId: String) -> Bool {
    pendingDeletions.values.contains { $0.instanceId == instanceId && $0.bookIds.contains(bookId) }
  }

  /// An explicit (re)download supersedes a staged deletion of the same book on its
  /// instance, mutating staging synchronously like bulk requeues.
  func cancelPendingDeletion(forBookId bookId: String, instanceId: String) async {
    await cancelPendingDeletions(forBookIds: [bookId], instanceId: instanceId)
  }

  /// An explicit bulk (re)download supersedes staged cancellations of those books on
  /// the same instance: matching IDs leave their staged entry, and an entry left empty
  /// is dismissed like tapping Undo. Other staged books and instances stay untouched.
  func cancelPendingDeletions(forBookIds bookIds: [String], instanceId: String) async {
    let ids = Set(bookIds)
    guard !ids.isEmpty else { return }
    let overlapping = pendingDeletions.values.filter { entry in
      entry.instanceId == instanceId && entry.bookIds.contains(where: ids.contains)
    }
    // Remove or shrink every matching entry synchronously first, so a toast whose
    // expiry already claimed it asynchronously finds nothing left to commit.
    var emptiedNotificationIds: [UUID] = []
    for entry in overlapping {
      let remaining = entry.bookIds.filter { !ids.contains($0) }
      if remaining.isEmpty {
        pendingDeletions.removeValue(forKey: entry.id)
        if let notificationId = entry.notificationId {
          emptiedNotificationIds.append(notificationId)
        }
      } else {
        pendingDeletions[entry.id]?.bookIds = remaining
      }
    }
    for notificationId in emptiedNotificationIds {
      await ErrorManager.shared.performAction(id: notificationId)
    }
    // Staging changed even if the queue did not (e.g. requeueing already-pending
    // books): let mounted Offline views show the rows again.
    if !overlapping.isEmpty {
      await refreshQueueStatus(instanceId: instanceId)
    }
  }

  /// A delete that already ran makes staged records for those books on the same
  /// instance redundant: shrink them synchronously and dismiss emptied toasts, whose
  /// commit and Undo would both no-op. Other instances and books stay staged.
  func dropPendingDeletions(forBookIds bookIds: [String], instanceId: String) async {
    await cancelPendingDeletions(forBookIds: bookIds, instanceId: instanceId)
  }

  @discardableResult
  func cancelDownload(
    bookId: String, instanceId: String? = nil, commit: Bool = true, syncSeriesStatus: Bool = true
  ) async -> Bool {
    let resolvedInstanceId = instanceId ?? AppConfig.current.instanceId
    // Live preparations and transfers belong to the active instance; a delayed commit
    // for another instance must not cancel its work on the same book ID.
    if resolvedInstanceId == AppConfig.current.instanceId {
      cancelPreparation(bookId: bookId)
      removeActiveTask(bookId)
      #if os(iOS)
        await BackgroundDownloadManager.shared.cancelDownloads(forBookId: bookId)
        clearBackgroundDownloadContext(bookId: bookId)
      #endif
    }
    guard
      await persistDownloadStatus(
        bookId: bookId, instanceId: resolvedInstanceId, status: .notDownloaded,
        syncSeriesStatus: syncSeriesStatus
      )
    else {
      resumeReadingWaiters(
        instanceId: resolvedInstanceId, bookId: bookId, status: .notDownloaded)
      return false
    }
    removeBookDirectory(instanceId: resolvedInstanceId, bookId: bookId)
    if commit {
      await postDownloadProjectionDidChange(bookId: bookId, instanceId: resolvedInstanceId)
      await refreshQueueStatus(instanceId: resolvedInstanceId)
    }
    return true
  }

  /// Cancel all live downloads of `instanceId` (used during cleanup). Live
  /// preparations and transfers belong to the active instance; cleaning up another
  /// instance must not disturb them.
  func cancelAllDownloads(instanceId: String = AppConfig.current.instanceId) async {
    guard instanceId == AppConfig.current.instanceId else {
      await refreshQueueStatus(instanceId: instanceId)
      return
    }
    var affectedBookIds: [String] = []
    for bookId in Array(preparingTasks.keys) {
      affectedBookIds.append(bookId)
      cancelPreparation(bookId: bookId)
      await persistDownloadStatus(bookId: bookId, instanceId: instanceId, status: .notDownloaded)
      resumeReadingWaiters(instanceId: instanceId, bookId: bookId, status: .notDownloaded)
    }
    let bookIds = Array(activeTasks.keys)
    affectedBookIds.append(contentsOf: bookIds.filter { !affectedBookIds.contains($0) })
    for (bookId, task) in activeTasks {
      task.cancel()
      await persistDownloadStatus(
        bookId: bookId, instanceId: instanceId, status: .notDownloaded
      )
    }
    activeTasks.removeAll()
    await postDownloadProjectionsDidChange(bookIds: affectedBookIds, instanceId: instanceId)
    await MainActor.run {
      for bookId in affectedBookIds {
        DownloadProgressTracker.shared.clearProgress(bookId: bookId)
      }
      DownloadProgressTracker.shared.finishDownload()
    }
    #if os(iOS)
      await LiveActivityManager.shared.endActivity()
    #endif
    await refreshQueueStatus(instanceId: instanceId)
  }

  func retryFailedDownloads(instanceId: String) async {
    guard canStartDownload(instanceId: instanceId) else { return }
    // Only books this account may re-download: never undo cancellations for the rest.
    let retryableIds: [String]
    do {
      retryableIds = try await DatabaseOperator.database().fetchRetryableFailedBookIds(
        instanceId: instanceId)
    } catch {
      logger.error("❌ Failed to read failed downloads for retry: \(error)")
      return
    }
    guard !retryableIds.isEmpty else { return }
    await cancelPendingDeletions(forBookIds: retryableIds, instanceId: instanceId)
    let committedIds: [String]
    do {
      committedIds = try await DatabaseOperator.database().retryFailedBooks(
        bookIds: retryableIds, instanceId: instanceId)
    } catch {
      logger.error("❌ Failed to retry failed downloads: \(error)")
      return
    }
    guard !committedIds.isEmpty else { return }
    await postDownloadProjectionsDidChange(bookIds: committedIds, instanceId: instanceId)
    await refreshQueueStatus(instanceId: instanceId)
    await syncDownloadQueue(instanceId: instanceId)
  }

  func cancelFailedDownloads(instanceId: String) async {
    let failedBookIds =
      ((try? await DatabaseOperator.database().fetchOfflineTaskItems(instanceId: instanceId)) ?? [])
      .filter { $0.isFailed }
      .map(\.bookId)
    try? await DatabaseOperator.database().cancelFailedBooks(instanceId: instanceId)
    await postDownloadProjectionsDidChange(bookIds: failedBookIds, instanceId: instanceId)
    await refreshQueueStatus(instanceId: instanceId)
  }

  func cancelDownload(bookId: String) async {
    let instanceId = AppConfig.current.instanceId
    await cancelDownload(bookId: bookId, instanceId: instanceId)
  }

  @discardableResult
  func removeBookAfterPermanentNotFound(bookId: String, instanceId: String) async -> Bool {
    #if os(iOS)
      await BackgroundDownloadManager.shared.cancelDownloads(forBookId: bookId)
      clearBackgroundDownloadContext(bookId: bookId)
    #endif

    removeActiveTask(bookId)
    do {
      try await DatabaseOperator.database().deleteLocalBookAfterNotFound(
        bookId: bookId,
        instanceId: instanceId
      )
    } catch {
      logger.error("❌ Failed to remove missing book \(bookId) from database: \(error)")
      return false
    }
    removeOfflineFiles(instanceId: instanceId, bookId: bookId)
    resumeReadingWaiters(instanceId: instanceId, bookId: bookId, status: .notDownloaded)
    await refreshQueueStatus(instanceId: instanceId)
    return true
  }

  func removeOfflineFiles(instanceId: String, bookId: String) {
    removeBookDirectory(instanceId: instanceId, bookId: bookId)

    #if os(iOS) || os(macOS)
      SpotlightIndexService.removeBook(bookId: bookId, instanceId: instanceId)
    #endif
  }
}
