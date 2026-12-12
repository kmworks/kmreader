//
// OfflineManager.swift
//
//

import Combine
import Foundation
import OSLog
import UniformTypeIdentifiers

#if os(iOS)
  import UIKit
#endif

#if os(iOS)
  private typealias BackgroundTaskID = UIBackgroundTaskIdentifier
#else
  private typealias BackgroundTaskID = Int
#endif

/// Actor for managing offline book downloads with proper thread isolation.
/// Download status is persisted in the local database via KomgaBook.downloadStatus.
/// Progress is tracked via DownloadProgressTracker for UI display.
@globalActor
actor OfflineManager {
  static let shared = OfflineManager()

  private var activeTasks: [String: Task<Void, Never>] = [:]
  private var readingDownloadRequests: [String: (instanceId: String, info: DownloadInfo)] = [:]
  private var readingDownloadRequestOrder: [String] = []
  private var syncTask: Task<Void, Never>?
  private var syncTaskID: UUID?
  private var isProcessingQueue = false
  /// Deletions staged behind an undo toast stay fully intact until the toast settles;
  /// the Offline pages filter these books out so rows look removed immediately.
  private var pendingDeletions: [UUID: PendingDownloadDeletion] = [:]
  #if os(iOS)
    private var foregroundDownloadInfoByBookId: [String: (instanceId: String, info: DownloadInfo)] = [:]
    private var liveActivityProgressSnapshots: [String: (progress: Double, updatedAt: Date)] = [:]
  #endif

  private let logger = AppLogger(.offline)
  private init() {
    _ = NotificationCenter.default.addObserver(
      forName: .fileDownloadProgress,
      object: nil,
      queue: .main
    ) { notification in
      guard
        let bookId = notification.userInfo?[DownloadProgressUserInfo.itemKey] as? String
      else {
        return
      }

      let receivedBytes =
        notification.userInfo?[DownloadProgressUserInfo.receivedKey] as? Int64 ?? 0
      let expectedBytes = notification.userInfo?[DownloadProgressUserInfo.expectedKey] as? Int64

      Task { @MainActor in
        DownloadProgressTracker.shared.updateProgress(
          bookId: bookId,
          receivedBytes: receivedBytes,
          expectedBytes: expectedBytes
        )
      }
      #if os(iOS)
        Task {
          await self.updateDownloadLiveActivityProgress(
            bookId: bookId,
            receivedBytes: receivedBytes,
            expectedBytes: expectedBytes
          )
        }
      #endif
    }

    #if os(iOS)
      // Schedule callback setup on main actor
      Task { @MainActor in
        await self.setupBackgroundDownloadCallbacks()
      }
    #endif
  }

  #if os(iOS)
    private func setupBackgroundDownloadCallbacks() async {
      let manager = await BackgroundDownloadManager.shared

      await MainActor.run {
        manager.onDownloadComplete = { [weak self] bookId, pageNumber, fileURL in
          guard let self = self else { return }
          Task {
            await self.handleBackgroundDownloadComplete(
              bookId: bookId, pageNumber: pageNumber, fileURL: fileURL)
          }
        }

        manager.onDownloadFailed = { [weak self] bookId, pageNumber, error in
          guard let self = self else { return }
          Task {
            await self.handleBackgroundDownloadFailed(
              bookId: bookId, pageNumber: pageNumber, error: error)
          }
        }

        manager.onDownloadProgress = { [weak self] bookId, receivedBytes, expectedBytes in
          guard let self = self else { return }
          Task {
            await self.updateDownloadLiveActivityProgress(
              bookId: bookId,
              receivedBytes: receivedBytes,
              expectedBytes: expectedBytes
            )
          }
        }

        manager.onAllDownloadsComplete = { [weak self] bookId in
          guard let self = self else { return }
          Task {
            await self.handleAllBackgroundDownloadsComplete(bookId: bookId)
          }
        }
      }
    }
  #endif

  private func bookDirectory(instanceId: String, bookId: String) -> URL {
    BookStorageLayout.bookDirectory(instanceId: instanceId, bookId: bookId)
  }

  /// Removes the book's offline directory if present. Never creates it.
  private func removeBookDirectory(instanceId: String, bookId: String) {
    let dir = BookStorageLayout.bookDirectoryURL(instanceId: instanceId, bookId: bookId)
    guard FileManager.default.fileExists(atPath: dir.path) else { return }
    do {
      try FileManager.default.removeItem(at: dir)
      logger.info("🗑️ Removed offline directory for book: \(bookId)")
    } catch {
      logger.error("❌ Failed to remove offline directory \(bookId): \(error)")
    }
  }

  /// Removes the book's offline directory only when it holds no files, so downloads
  /// that failed or were cancelled before writing content don't leave empty shells
  /// behind. Directories with partial content are kept for resume on retry.
  private func removeBookDirectoryIfEmpty(instanceId: String, bookId: String) {
    let dir = BookStorageLayout.bookDirectoryURL(instanceId: instanceId, bookId: bookId)
    var isDir: ObjCBool = false
    guard FileManager.default.fileExists(atPath: dir.path, isDirectory: &isDir),
      isDir.boolValue
    else { return }
    do {
      guard try !BookStorageLayout.directoryContainsFiles(dir) else { return }
      try FileManager.default.removeItem(at: dir)
      logger.info("🗑️ Removed empty offline directory for book: \(bookId)")
    } catch {
      logger.error("❌ Failed to remove empty offline directory \(bookId): \(error)")
    }
  }

  // MARK: - Public API

  private nonisolated func canStartDownload(
    instanceId: String, kind: DownloadContentKind? = nil
  ) -> Bool {
    guard instanceId != LocalInstance.instanceId, !AppConfig.current.isLocal else { return false }
    let capabilities = AppConfig.capabilities
    if let kind {
      return capabilities.canDownload(kind)
    }
    return capabilities.canReadOnline
  }

  private nonisolated func permissionError(for kind: DownloadContentKind? = nil) -> AppErrorType {
    guard AppConfig.capabilities.canReadOnline else {
      return .readingPermissionRequired
    }
    if kind == .pages {
      return .pageStreamingPermissionRequired
    }
    return .downloadPermissionRequired
  }

  /// Get the download status of a book from the local database.
  func getDownloadStatus(bookId: String) async -> DownloadStatus {
    await getDownloadStatus(bookId: bookId, instanceId: AppConfig.current.instanceId)
  }

  func getDownloadStatus(bookId: String, instanceId: String) async -> DownloadStatus {
    await readDownloadStatus(bookId: bookId, instanceId: instanceId) ?? .notDownloaded
  }

  /// `nil` means the status could not be read. Paths that queue, cancel, or delete
  /// on the status must stop there instead of treating the book as not downloaded.
  private func readDownloadStatus(bookId: String, instanceId: String) async -> DownloadStatus? {
    do {
      return try await DatabaseOperator.database().getDownloadStatus(bookId: bookId, instanceId: instanceId)
    } catch {
      logger.error("❌ Failed to read download status for book \(bookId): \(error)")
      return nil
    }
  }

  /// Returns false when the status could not be written. Callers that pair the
  /// status with on-disk changes or a queue advance must stop on false, or disk
  /// and database drift apart.
  @discardableResult
  private func persistDownloadStatus(
    bookId: String,
    instanceId: String,
    status: DownloadStatus,
    downloadAt: Date? = nil,
    downloadedSize: Int64? = nil,
    syncSeriesStatus: Bool = true
  ) async -> Bool {
    do {
      try await DatabaseOperator.database().updateBookDownloadStatus(
        bookId: bookId,
        instanceId: instanceId,
        status: status,
        downloadAt: downloadAt,
        downloadedSize: downloadedSize,
        syncSeriesStatus: syncSeriesStatus
      )
      switch status {
      case .downloaded, .failed, .notDownloaded:
        resumeReadingWaiters(instanceId: instanceId, bookId: bookId, status: status)
      case .pending:
        break
      }
      return true
    } catch {
      logger.error("❌ Failed to persist download status for book \(bookId): \(error)")
      return false
    }
  }

  func markBookFailed(bookId: String, instanceId: String, message: String) async {
    await persistDownloadStatus(
      bookId: bookId, instanceId: instanceId, status: .failed(error: message))
    await postDownloadProjectionDidChange(bookId: bookId, instanceId: instanceId)
    await refreshQueueStatus(instanceId: instanceId)
  }

  func refreshDownloadedBookSize(instanceId: String, bookId: String) async {
    guard await isBookDownloaded(bookId: bookId, instanceId: instanceId) else { return }
    let bookDir = BookStorageLayout.bookDirectoryURL(instanceId: instanceId, bookId: bookId)
    guard let size = try? BookStorageLayout.calculateDirectorySize(bookDir) else { return }

    await persistDownloadStatus(
      bookId: bookId,
      instanceId: instanceId,
      status: .downloaded,
      downloadedSize: size
    )
    await postDownloadProjectionDidChange(bookId: bookId, instanceId: instanceId)
  }

  /// `nil` means the queue could not be read, which is not an empty queue.
  private func readQueueSummary(instanceId: String) async -> DownloadQueueSummary? {
    do {
      return try await DatabaseOperator.database().fetchDownloadQueueSummary(instanceId: instanceId)
    } catch {
      logger.error("❌ Failed to read download queue summary: \(error)")
      return nil
    }
  }

  /// Check if a book is downloaded.
  func isBookDownloaded(bookId: String) async -> Bool {
    await isBookDownloaded(bookId: bookId, instanceId: AppConfig.current.instanceId)
  }

  func isBookDownloaded(bookId: String, instanceId: String) async -> Bool {
    if case .downloaded = await getDownloadStatus(bookId: bookId, instanceId: instanceId) {
      return true
    }
    return false
  }

  func toggleDownload(instanceId: String, info: DownloadInfo) async {
    guard instanceId != LocalInstance.instanceId else { return }
    // Toggling a book whose removal is still staged cancels the removal instead.
    if isPendingDeletion(bookId: info.bookId) {
      await cancelPendingDeletion(forBookId: info.bookId)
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
      await cancelPendingDeletion(forBookId: info.bookId)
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
  /// series browse and series download rollups need; backfill it from the server.
  private func ensureSeriesRow(instanceId: String, bookId: String) async {
    do {
      let database = try await DatabaseOperator.database()
      guard let seriesId = await database.fetchMissingSeriesId(bookId: bookId, instanceId: instanceId)
      else { return }
      let series = try await SeriesService.getOneSeries(id: seriesId)
      await database.upsertSeries(dto: series, instanceId: instanceId)
      await database.syncSeriesDownloadStatus(seriesId: seriesId, instanceId: instanceId)
    } catch {
      logger.warning("⚠️ Failed to backfill series row for book \(bookId): \(error)")
    }
  }

  func retryDownload(instanceId: String, bookId: String) async {
    let kind = await DatabaseOperator.databaseIfConfigured()?.fetchBook(id: bookId)?.downloadInfo
      .kind
    guard canStartDownload(instanceId: instanceId, kind: kind) else {
      await MainActor.run {
        ErrorManager.shared.alert(error: permissionError(for: kind))
      }
      return
    }
    await cancelPendingDeletion(forBookId: bookId)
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

  private var readingDownloadWaiters: [String: [UUID: CheckedContinuation<DownloadStatus, Never>]] =
    [:]

  private func readingWaiterKey(instanceId: String, bookId: String) -> String {
    "\(instanceId)/\(bookId)"
  }

  /// Waits until a book is downloaded for reading, fails, or is cancelled.
  /// Resumed directly from `persistDownloadStatus` instead of polling.
  func ensureReadableForReading(instanceId: String, info: DownloadInfo) async throws {
    if case .downloaded = await getDownloadStatus(bookId: info.bookId, instanceId: instanceId) {
      return
    }
    guard !AppConfig.isOffline else { throw AppErrorType.networkUnavailable }
    guard canStartDownload(instanceId: instanceId, kind: info.kind) else {
      throw permissionError(for: info.kind)
    }

    let key = readingWaiterKey(instanceId: instanceId, bookId: info.bookId)
    let waiterID = UUID()

    let status = await withTaskCancellationHandler {
      await withCheckedContinuation { continuation in
        readingDownloadWaiters[key, default: [:]][waiterID] = continuation
        Task {
          await self.startReadingDownloadIfNeeded(instanceId: instanceId, info: info)
        }
      }
    } onCancel: {
      Task { await self.removeReadingWaiter(key: key, waiterID: waiterID) }
    }

    try Task.checkCancellation()
    switch status {
    case .downloaded:
      return
    case .failed(let error):
      throw AppErrorType.operationFailed(message: error)
    case .notDownloaded:
      throw AppErrorType.operationFailed(
        message: String(localized: "Download did not start. Please try again.")
      )
    case .pending:
      try await ensureReadableForReading(instanceId: instanceId, info: info)
    }
  }

  private func startReadingDownloadIfNeeded(instanceId: String, info: DownloadInfo) async {
    if case .downloaded = await getDownloadStatus(bookId: info.bookId, instanceId: instanceId) {
      resumeReadingWaiters(instanceId: instanceId, bookId: info.bookId, status: .downloaded)
      return
    }
    await downloadForReading(instanceId: instanceId, info: info)
    // A transient DB read failure (`nil`) must not fail an active download,
    // but a missing book record must not leave the reader waiting forever.
    guard let status = await readDownloadStatus(bookId: info.bookId, instanceId: instanceId) else {
      if let database = await DatabaseOperator.databaseIfConfigured(),
        (try? await database.fetchBookDisplayItem(bookId: info.bookId, instanceId: instanceId)) == nil
      {
        resumeReadingWaiters(
          instanceId: instanceId, bookId: info.bookId,
          status: .failed(
            error: AppErrorType.missingRequiredData(
              message: String(localized: "Book record is unavailable.")
            )
            .localizedDescription))
      }
      return
    }
    switch status {
    case .downloaded, .failed, .notDownloaded:
      resumeReadingWaiters(instanceId: instanceId, bookId: info.bookId, status: status)
    case .pending:
      if AppConfig.isOffline {
        failReadingWaitersForOffline()
      }
    }
  }

  /// Unblocks readers waiting on downloads paused or silently waiting for
  /// connectivity while offline. Persisted statuses stay `.pending` so queued
  /// downloads still resume automatically once back online.
  func failReadingWaitersForOffline() {
    guard !readingDownloadWaiters.isEmpty else { return }
    let status = DownloadStatus.failed(
      error: AppErrorType.networkUnavailable.localizedDescription)
    let waiters = readingDownloadWaiters
    readingDownloadWaiters.removeAll()
    for (_, continuations) in waiters {
      for (_, continuation) in continuations {
        continuation.resume(returning: status)
      }
    }
  }

  private func removeReadingWaiter(key: String, waiterID: UUID) {
    guard let continuation = readingDownloadWaiters[key]?.removeValue(forKey: waiterID) else {
      return
    }
    if readingDownloadWaiters[key]?.isEmpty == true {
      readingDownloadWaiters.removeValue(forKey: key)
    }
    continuation.resume(returning: .notDownloaded)
  }

  private func resumeReadingWaiters(instanceId: String, bookId: String, status: DownloadStatus) {
    let key = readingWaiterKey(instanceId: instanceId, bookId: bookId)
    guard let waiters = readingDownloadWaiters.removeValue(forKey: key) else { return }
    for (_, continuation) in waiters {
      continuation.resume(returning: status)
    }
  }

  func downloadForReading(instanceId: String, info: DownloadInfo) async {
    guard instanceId != LocalInstance.instanceId else {
      resumeReadingWaiters(
        instanceId: instanceId, bookId: info.bookId,
        status: .failed(error: APIError.noServer.localizedDescription))
      return
    }
    guard canStartDownload(instanceId: instanceId, kind: info.kind) else {
      resumeReadingWaiters(
        instanceId: instanceId, bookId: info.bookId,
        status: .failed(error: permissionError(for: info.kind).localizedDescription))
      return
    }
    guard let status = await readDownloadStatus(bookId: info.bookId, instanceId: instanceId) else { return }

    switch status {
    case .downloaded:
      removeReadingDownloadRequest(bookId: info.bookId)
      return
    case .notDownloaded, .failed:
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
    case .pending:
      break
    }

    addReadingDownloadRequest(instanceId: instanceId, info: info)
    await refreshQueueStatus(instanceId: instanceId)
    _ = await startNextReadingDownload(instanceId: instanceId)
  }

  func deleteBook(
    instanceId: String, bookId: String, commit: Bool = true, syncSeriesStatus: Bool = true
  ) async {
    dropPendingDeletions(forBookIds: [bookId])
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

  /// Delete the staged books, flipping their active protection sources to manual first
  /// when they must not be re-downloaded by a policy.
  private func deleteStagedBooks(
    _ entry: PendingDownloadDeletion, protectFromRedownload: Bool
  ) async {
    if protectFromRedownload {
      try? await DatabaseOperator.database().updateOfflineProtectionSourcesToManual(
        bookIds: entry.bookIds,
        instanceId: entry.instanceId
      )
    }
    for bookId in entry.bookIds {
      await deleteBook(
        instanceId: entry.instanceId, bookId: bookId, commit: false, syncSeriesStatus: false)
    }
    for seriesId in entry.seriesIds {
      try? await DatabaseOperator.database().syncSeriesDownloadStatus(
        seriesId: seriesId, instanceId: entry.instanceId)
    }
    // Also sync readlists containing these books
    try? await DatabaseOperator.database().syncReadListsContainingBooks(
      bookIds: entry.bookIds, instanceId: entry.instanceId)
    await postDownloadProjectionsDidChange(bookIds: entry.bookIds, instanceId: entry.instanceId)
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

    let seriesIds = Set(readBooks.map { $0.seriesId })
    let bookIds = readBooks.map(\.id)

    for book in readBooks {
      await deleteBook(
        instanceId: instanceId, bookId: book.id, commit: false, syncSeriesStatus: false)
    }

    for seriesId in seriesIds {
      try? await DatabaseOperator.database().syncSeriesDownloadStatus(
        seriesId: seriesId, instanceId: instanceId)
    }
    // Also sync readlists containing these books
    try? await DatabaseOperator.database().syncReadListsContainingBooks(
      bookIds: bookIds, instanceId: instanceId)
    await postDownloadProjectionsDidChange(
      bookIds: bookIds,
      instanceId: instanceId
    )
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
    seriesIds: Set<String>, instanceId: String, bookIds: [String], message: String
  ) async {
    await stagePendingDeletion(
      seriesIds: seriesIds, instanceId: instanceId, bookIds: bookIds, message: message,
      kind: .manualBooks)
  }

  func deleteAllDownloadedBooksWithUndo(message: String) async {
    let instanceId = AppConfig.current.instanceId
    let books =
      (try? await DatabaseOperator.database().fetchDownloadedBooks(instanceId: instanceId)) ?? []
    guard !books.isEmpty else { return }
    await stagePendingDeletion(
      seriesIds: Set(books.map(\.seriesId)), instanceId: instanceId, bookIds: books.map(\.id),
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
      seriesIds: Set(books.map(\.seriesId)), instanceId: instanceId, bookIds: books.map(\.id),
      message: message, kind: .readBooks)
  }

  /// Stage a queue-task cancellation (pending/failed download) behind an undo toast.
  func cancelDownloadWithUndo(instanceId: String, bookId: String, message: String) async {
    await stagePendingDeletion(
      seriesIds: [], instanceId: instanceId, bookIds: [bookId], message: message,
      kind: .cancelDownload)
  }

  /// Stage pending/failed download tasks behind an undo toast, keeping completed downloads.
  func cancelDownloadsWithUndo(
    seriesIds: Set<String>, instanceId: String, bookIds: [String], message: String
  ) async {
    await stagePendingDeletion(
      seriesIds: seriesIds, instanceId: instanceId, bookIds: bookIds, message: message,
      kind: .cancelDownload)
  }

  func cancelSeriesDownloadWithUndo(seriesId: String, instanceId: String, message: String) async {
    guard let database = try? await DatabaseOperator.database() else { return }
    let bookIds = await database.fetchSeriesDownloadTaskBookIds(
      seriesId: seriesId, instanceId: instanceId)
    guard !bookIds.isEmpty else { return }
    await cancelDownloadsWithUndo(
      seriesIds: [seriesId], instanceId: instanceId, bookIds: bookIds, message: message)
  }

  func cancelReadListDownloadWithUndo(readListId: String, instanceId: String, message: String) async {
    guard let database = try? await DatabaseOperator.database() else { return }
    let bookIds = await database.fetchReadListDownloadTaskBookIds(
      readListId: readListId, instanceId: instanceId)
    guard !bookIds.isEmpty else { return }
    await cancelDownloadsWithUndo(
      seriesIds: [], instanceId: instanceId, bookIds: bookIds, message: message)
  }

  /// Stage a single downloaded book's removal behind an undo toast (plain delete on
  /// commit, mirroring toggle-off semantics — no protection-source flip).
  func deleteBookWithUndo(instanceId: String, bookId: String, message: String) async {
    await stagePendingDeletion(
      seriesIds: [], instanceId: instanceId, bookIds: [bookId], message: message,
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
      seriesIds: [seriesId], instanceId: instanceId, bookIds: bookIds, message: message,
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
      seriesIds: [], instanceId: instanceId, bookIds: bookIds, message: message,
      kind: readOnly ? .readListRead(readListId: readListId) : .readListAll(readListId: readListId))
  }

  private func stagePendingDeletion(
    seriesIds: Set<String>, instanceId: String, bookIds: [String], message: String,
    kind: PendingDownloadDeletion.CommitKind
  ) async {
    let alreadyStaged = Set(pendingDeletions.values.flatMap(\.bookIds))
    let bookIds = bookIds.filter { !alreadyStaged.contains($0) }
    guard !bookIds.isEmpty else { return }
    let entryId = UUID()
    pendingDeletions[entryId] = PendingDownloadDeletion(
      id: entryId, instanceId: instanceId, seriesIds: seriesIds, bookIds: bookIds, kind: kind)
    let notificationId = await ErrorManager.shared.notifyUndo(
      message: message,
      commit: { [weak self] in await self?.commitPendingDeletion(id: entryId) },
      cancel: { [weak self] in await self?.cancelStagedDeletion(id: entryId) }
    )
    pendingDeletions[entryId]?.notificationId = notificationId
  }

  /// The toast's Undo drops the staged record; the books were never touched, so the
  /// queue-status bump is only to make the Offline pages reload and un-hide the rows.
  private func cancelStagedDeletion(id: UUID) async {
    guard let entry = pendingDeletions.removeValue(forKey: id) else { return }
    await refreshQueueStatus(instanceId: entry.instanceId)
  }

  /// Commits exactly the books captured at staging time: anything downloaded during
  /// the undo window was never staged and must survive.
  private func commitPendingDeletion(id: UUID) async {
    guard let entry = pendingDeletions.removeValue(forKey: id) else { return }
    switch entry.kind {
    case .manualBooks, .allDownloaded:
      await deleteStagedBooks(entry, protectFromRedownload: true)
    case .readBooks:
      await deleteStagedBooks(entry, protectFromRedownload: false)
    case .cancelDownload:
      try? await DatabaseOperator.database().updateOfflineProtectionSourcesToManual(
        bookIds: entry.bookIds,
        instanceId: entry.instanceId
      )
      for bookId in entry.bookIds {
        await cancelDownload(
          bookId: bookId, instanceId: entry.instanceId, commit: false, syncSeriesStatus: false)
      }
      for seriesId in entry.seriesIds {
        try? await DatabaseOperator.database().syncSeriesDownloadStatus(
          seriesId: seriesId, instanceId: entry.instanceId)
      }
      try? await DatabaseOperator.database().syncReadListsContainingBooks(
        bookIds: entry.bookIds, instanceId: entry.instanceId)
      await postDownloadProjectionsDidChange(bookIds: entry.bookIds, instanceId: entry.instanceId)
      await refreshQueueStatus(instanceId: entry.instanceId)
      triggerSync(instanceId: entry.instanceId)
    case .singleBook:
      for bookId in entry.bookIds {
        await deleteBook(instanceId: entry.instanceId, bookId: bookId)
      }
    case .seriesAll(let seriesId):
      try? await DatabaseOperator.database().removeSeriesOffline(
        seriesId: seriesId, instanceId: entry.instanceId, onlyBookIds: Set(entry.bookIds))
    case .seriesRead(let seriesId):
      try? await DatabaseOperator.database().removeSeriesReadOffline(
        seriesId: seriesId, instanceId: entry.instanceId, onlyBookIds: Set(entry.bookIds))
    case .readListAll(let readListId):
      try? await DatabaseOperator.database().removeReadListOffline(
        readListId: readListId, instanceId: entry.instanceId, onlyBookIds: Set(entry.bookIds))
    case .readListRead(let readListId):
      try? await DatabaseOperator.database().removeReadListReadOffline(
        readListId: readListId, instanceId: entry.instanceId, onlyBookIds: Set(entry.bookIds))
    }

    // Bulk removals update downloadStatusRaw directly in SQL; notify waiters of
    // their resulting status (already-resumed waiters are a no-op).
    for bookId in entry.bookIds {
      guard
        readingDownloadWaiters[readingWaiterKey(instanceId: entry.instanceId, bookId: bookId)]
          != nil,
        let status = await readDownloadStatus(bookId: bookId, instanceId: entry.instanceId)
      else { continue }
      switch status {
      case .downloaded, .failed, .notDownloaded:
        resumeReadingWaiters(instanceId: entry.instanceId, bookId: bookId, status: status)
      case .pending:
        break
      }
    }
  }

  private func isPendingDeletion(bookId: String) -> Bool {
    pendingDeletions.values.contains { $0.bookIds.contains(bookId) }
  }

  /// An explicit (re)download supersedes a staged deletion of the same book: dismiss
  /// its toast like tapping Undo and keep the book.
  private func cancelPendingDeletion(forBookId bookId: String) async {
    guard let entry = pendingDeletions.values.first(where: { $0.bookIds.contains(bookId) })
    else { return }
    if let notificationId = entry.notificationId {
      await ErrorManager.shared.performAction(id: notificationId)
    } else {
      await cancelStagedDeletion(id: entry.id)
    }
  }

  /// A delete that already ran makes any staged record for the same books redundant:
  /// drop the record and dismiss its toast, whose commit and Undo would both no-op.
  private func dropPendingDeletions(forBookIds bookIds: [String]) {
    let stale = pendingDeletions.values.filter { entry in
      entry.bookIds.contains(where: bookIds.contains)
    }
    for entry in stale {
      pendingDeletions.removeValue(forKey: entry.id)
      if let notificationId = entry.notificationId {
        Task { await ErrorManager.shared.performAction(id: notificationId) }
      }
    }
  }

  /// Cleanup orphaned offline files that no longer have corresponding local database entries.
  /// Returns the number of orphaned directories deleted and total bytes freed.
  func cleanupOrphanedFiles() async throws -> (deletedCount: Int, bytesFreed: Int64) {
    let fm = FileManager.default
    let baseDir = BookStorageLayout.baseDirectory()
    guard let instanceDirNames = try? fm.contentsOfDirectory(atPath: baseDir.path) else {
      return (0, 0)
    }

    let currentInstanceId = AppConfig.current.instanceId
    var totalDeletedCount = 0
    var totalBytesFreed: Int64 = 0

    for instanceDirName in instanceDirNames {
      let instanceDir = baseDir.appendingPathComponent(instanceDirName)
      var isDir: ObjCBool = false
      guard fm.fileExists(atPath: instanceDir.path, isDirectory: &isDir), isDir.boolValue else {
        continue
      }

      // `offlineDirectory` maps an empty instance id to "default".
      let instanceId = instanceDirName == "default" ? "" : instanceDirName
      // Local library directories hold rebuildable derivatives owned by local
      // book records, not server download intents.
      if instanceId == LocalInstance.instanceId { continue }
      let result = try await cleanupOrphanedBookDirectories(
        instanceId: instanceId,
        instanceDir: instanceDir,
        skipInFlight: instanceId == currentInstanceId
      )
      totalDeletedCount += result.deletedCount
      totalBytesFreed += result.bytesFreed

      if BookStorageLayout.isDirectoryEmpty(at: instanceDir) {
        try? fm.removeItem(at: instanceDir)
      }
    }

    if totalDeletedCount > 0 {
      logger.info(
        "✅ Cleanup complete: \(totalDeletedCount) orphaned directories, \(totalBytesFreed) bytes freed")
    }

    return (totalDeletedCount, totalBytesFreed)
  }

  private func cleanupOrphanedBookDirectories(
    instanceId: String,
    instanceDir: URL,
    skipInFlight: Bool
  ) async throws -> (deletedCount: Int, bytesFreed: Int64) {
    let fm = FileManager.default
    guard let contents = try? fm.contentsOfDirectory(atPath: instanceDir.path) else {
      return (0, 0)
    }

    // Books with an active download state; anything else on disk is orphaned.
    let statusesByBookId = try await DatabaseOperator.database()
      .fetchDownloadStatusesByBookId(instanceId: instanceId)

    var inFlightBookIds = Set<String>()
    if skipInFlight {
      inFlightBookIds.formUnion(activeTasks.keys)
      #if os(iOS)
        inFlightBookIds.formUnion(backgroundDownloadInfo.keys)
      #endif
    }

    var deletedCount = 0
    var bytesFreed: Int64 = 0
    var contentlessDownloadedBookIds: [String] = []
    var uninspectableCount = 0
    var firstInspectionError: Error?

    for bookId in contents {
      let bookDir = instanceDir.appendingPathComponent(bookId)

      // Skip if not a directory
      var isDir: ObjCBool = false
      guard fm.fileExists(atPath: bookDir.path, isDirectory: &isDir), isDir.boolValue else {
        continue
      }

      if inFlightBookIds.contains(bookId) {
        continue
      }

      // A directory that cannot be read is left alone: only a confirmed absence of
      // files may count as lost content.
      let hasFiles: Bool
      do {
        hasFiles = try BookStorageLayout.directoryContainsFiles(bookDir)
      } catch {
        uninspectableCount += 1
        if firstInspectionError == nil {
          firstInspectionError = error
        }
        continue
      }

      switch statusesByBookId[bookId] {
      case "downloaded":
        // A downloaded book whose directory holds no files lost its content (purged
        // cache or interrupted finalize): drop the shell and reset its status below
        // so it no longer reads as downloaded.
        guard !hasFiles else { continue }
        contentlessDownloadedBookIds.append(bookId)
      case .some:
        // Pending/failed downloads keep partial content for resume on retry.
        guard !hasFiles else { continue }
      case .none:
        break
      }

      if let size = try? BookStorageLayout.calculateDirectorySize(bookDir) {
        bytesFreed += size
      }

      do {
        try fm.removeItem(at: bookDir)
        deletedCount += 1
        logger.info("🗑️ Cleaned up orphaned offline directory: \(bookId)")
      } catch {
        logger.error("❌ Failed to cleanup orphaned directory \(bookId): \(error)")
      }
    }

    if let firstInspectionError {
      logger.error(
        "❌ Skipped \(uninspectableCount) offline directories that could not be inspected: \(firstInspectionError)"
      )
    }

    for bookId in contentlessDownloadedBookIds {
      await persistDownloadStatus(
        bookId: bookId, instanceId: instanceId, status: .notDownloaded)
    }
    if !contentlessDownloadedBookIds.isEmpty {
      await postDownloadProjectionsDidChange(
        bookIds: contentlessDownloadedBookIds, instanceId: instanceId)
    }

    return (deletedCount, bytesFreed)
  }

  @discardableResult
  func cancelDownload(
    bookId: String, instanceId: String? = nil, commit: Bool = true, syncSeriesStatus: Bool = true
  ) async -> Bool {
    removeActiveTask(bookId)
    let resolvedInstanceId = instanceId ?? AppConfig.current.instanceId
    #if os(iOS)
      await BackgroundDownloadManager.shared.cancelDownloads(forBookId: bookId)
      clearBackgroundDownloadContext(bookId: bookId)
    #endif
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

  /// Cancel all active downloads (used during cleanup).
  func cancelAllDownloads() async {
    let instanceId = AppConfig.current.instanceId
    let bookIds = Array(activeTasks.keys)
    for (bookId, task) in activeTasks {
      task.cancel()
      await persistDownloadStatus(
        bookId: bookId, instanceId: instanceId, status: .notDownloaded
      )
    }
    activeTasks.removeAll()
    await postDownloadProjectionsDidChange(bookIds: bookIds, instanceId: instanceId)
    await MainActor.run {
      for bookId in bookIds {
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
    let failedBookIds =
      ((try? await DatabaseOperator.database().fetchOfflineTaskItems(instanceId: instanceId)) ?? [])
      .filter { $0.isFailed }
      .map(\.bookId)
    try? await DatabaseOperator.database().retryFailedBooks(instanceId: instanceId)
    await postDownloadProjectionsDidChange(bookIds: failedBookIds, instanceId: instanceId)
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

  /// Trigger the download queue processing in the background.
  /// - Parameter restart: If true, cancels any pending debounce and runs immediately.
  nonisolated func triggerSync(instanceId: String, restart: Bool = false) {
    Task {
      await performDebouncedSync(instanceId: instanceId, restart: restart)
    }
  }

  private func performDebouncedSync(instanceId: String, restart: Bool) async {
    syncTask?.cancel()

    let currentID = UUID()
    syncTaskID = currentID

    syncTask = Task {
      if !restart {
        try? await Task.sleep(for: .seconds(2))
      }

      guard !Task.isCancelled else { return }

      // If we are still the current task (didn't get replaced during sleep),
      // we clear the reference so future triggers don't cancel us while we run.
      if syncTaskID == currentID {
        syncTask = nil
        syncTaskID = nil
      }

      await syncDownloadQueue(instanceId: instanceId)
    }
  }

  private func startBackgroundTask() async -> BackgroundTaskID {
    #if os(iOS)
      return await UIApplication.shared.beginBackgroundTask(withName: "OfflineMetadataFetch") {
        // If the task expires, there's not much we can do but log it
      }
    #else
      return 0
    #endif
  }

  private func endBackgroundTask(_ identifier: BackgroundTaskID) async {
    #if os(iOS)
      if identifier != .invalid {
        await UIApplication.shared.endBackgroundTask(identifier)
      }
    #endif
  }

  private func syncDownloadQueue(instanceId: String) async {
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

  private func addReadingDownloadRequest(instanceId: String, info: DownloadInfo) {
    if readingDownloadRequests[info.bookId] == nil {
      readingDownloadRequestOrder.append(info.bookId)
    }
    readingDownloadRequests[info.bookId] = (instanceId: instanceId, info: info)
  }

  private func removeReadingDownloadRequest(bookId: String) {
    readingDownloadRequests.removeValue(forKey: bookId)
    readingDownloadRequestOrder.removeAll { $0 == bookId }
  }

  private func startNextReadingDownload(instanceId: String) async -> Bool {
    guard instanceId == AppConfig.current.instanceId, !AppConfig.current.isLocal else { return false }
    guard !AppConfig.isOffline else {
      failReadingWaitersForOffline()
      return false
    }
    guard activeTasks.isEmpty else { return false }

    while let bookId = readingDownloadRequestOrder.first(where: {
      readingDownloadRequests[$0]?.instanceId == instanceId
    }) {
      guard let request = readingDownloadRequests[bookId] else {
        readingDownloadRequestOrder.removeAll { $0 == bookId }
        continue
      }

      guard let status = await readDownloadStatus(bookId: bookId, instanceId: request.instanceId) else {
        return false
      }
      switch status {
      case .pending:
        removeReadingDownloadRequest(bookId: bookId)
        guard canStartDownload(instanceId: request.instanceId, kind: request.info.kind) else {
          _ = await persistDownloadStatus(
            bookId: bookId,
            instanceId: request.instanceId,
            status: .failed(error: permissionError(for: request.info.kind).localizedDescription)
          )
          await postDownloadProjectionDidChange(bookId: bookId, instanceId: request.instanceId)
          await refreshQueueStatus(instanceId: request.instanceId)
          continue
        }
        switch await startDownload(instanceId: request.instanceId, info: request.info) {
        case .started:
          return true
        case .skipped:
          continue
        case .stop:
          return false
        }
      case .downloaded, .notDownloaded, .failed:
        removeReadingDownloadRequest(bookId: bookId)
      }
    }

    return false
  }

  private func syncMissingOfflineEpubProgressions(instanceId: String) async {
    let bookIds =
      (try? await DatabaseOperator.database().fetchOfflineEpubBookIdsMissingProgression(
        instanceId: instanceId
      )) ?? []
    guard !bookIds.isEmpty else { return }

    logger.info(
      "📥 Syncing missing EPUB progression for \(bookIds.count) offline books with non-zero progress"
    )

    var syncedCount = 0
    var failedCount = 0

    for bookId in bookIds {
      let remoteState = await BookService.fetchRemoteWebPubProgression(bookId: bookId)

      switch remoteState {
      case .available(let progression):
        try? await DatabaseOperator.database().updateBookEpubProgression(
          bookId: bookId,
          progression: progression
        )
        syncedCount += 1
      case .missing:
        try? await DatabaseOperator.database().updateBookEpubProgression(
          bookId: bookId,
          progression: nil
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
        try? await DatabaseOperator.database().updateBookEpubProgression(
          bookId: bookId,
          progression: nil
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

  private enum DownloadStartOutcome {
    /// A transfer is now running (or already active) for the book.
    case started
    /// The book reached a durable terminal state without starting; advance the queue.
    case skipped
    /// Persisting the terminal state failed; stop the queue instead of spinning.
    case stop
  }

  private func startDownload(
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

  #if os(iOS)
    private func startBackgroundDownload(
      instanceId: String, info: DownloadInfo, bookDir: URL
    ) async -> DownloadStartOutcome {
      logger.info("⬇️ Starting background download for book: \(info.bookInfo) (\(info.bookId))")

      do {
        await startDownloadLiveActivity(
          instanceId: instanceId, seriesTitle: info.seriesTitle, bookInfo: info.bookInfo)

        switch info.kind {
        case .epubWebPub:
          try await savePageMetadataFromServer(bookId: info.bookId, bookDir: bookDir)
          let webPubManifest = try await BookService.getBookWebPubManifest(bookId: info.bookId)
          try? await DatabaseOperator.database().updateBookWebPubManifest(
            bookId: info.bookId,
            manifest: webPubManifest
          )
          try BookStorageLayout.writeWebPubManifestSidecar(webPubManifest, to: bookDir)
          return try await scheduleBackgroundEpubDownload(
            instanceId: instanceId,
            info: info,
            bookDir: bookDir
          )
        case .epubDivina:
          let manifest = try await BookService.getBookManifest(id: info.bookId)
          await saveDivinaManifestTOC(bookId: info.bookId, manifest: manifest)
          try await savePageMetadataFromServer(bookId: info.bookId, bookDir: bookDir)
          return try await scheduleBackgroundEpubDownload(
            instanceId: instanceId,
            info: info,
            bookDir: bookDir
          )
        case .pdf:
          try await savePageMetadataFromServer(bookId: info.bookId)
          return try await scheduleBackgroundPdfDownload(
            instanceId: instanceId,
            info: info,
            bookDir: bookDir
          )
        case .archiveImages(let format):
          try await savePageMetadataFromServer(bookId: info.bookId, bookDir: bookDir)
          return try await scheduleBackgroundImageArchiveDownload(
            instanceId: instanceId,
            info: info,
            format: format,
            bookDir: bookDir
          )
        case .pages:
          let pages = try await savePageMetadataFromServer(bookId: info.bookId, bookDir: bookDir)
          await saveDivinaManifestTOCFromServerIfAvailable(bookId: info.bookId)
          return try await scheduleBackgroundPageDownloads(
            instanceId: instanceId,
            info: info,
            bookDir: bookDir,
            pages: pages
          )
        }
      } catch {
        if isPermanentNotFound(error) {
          logger.info(
            "🧹 Book \(info.bookId) no longer exists on server; removing local record"
          )
          let removed = await removeBookAfterPermanentNotFound(
            bookId: info.bookId, instanceId: instanceId)
          return removed ? .skipped : .stop
        }
        logger.error("❌ Failed to start background download for \(info.bookId): \(error)")
        await BackgroundDownloadManager.shared.cancelDownloads(forBookId: info.bookId)
        clearBackgroundDownloadContext(bookId: info.bookId)
        removeActiveTask(info.bookId)
        removeBookDirectoryIfEmpty(instanceId: instanceId, bookId: info.bookId)
        guard
          await persistDownloadStatus(
            bookId: info.bookId,
            instanceId: instanceId,
            status: .failed(error: error.diagnosticDescription)
          )
        else { return .stop }
        await postDownloadProjectionDidChange(bookId: info.bookId, instanceId: instanceId)
        await refreshQueueStatus(instanceId: instanceId)
        return .skipped
      }
    }

    private func scheduleBackgroundPageDownloads(
      instanceId: String,
      info: DownloadInfo,
      bookDir: URL,
      pages: [BookPage]
    ) async throws -> DownloadStartOutcome {
      let totalTaskCount = pages.count
      guard totalTaskCount > 0 else {
        await DownloadProgressTracker.shared.updateProgress(bookId: info.bookId, value: 1.0)
        // Completed synchronously: the caller's queue loop advances after the
        // durable status write instead of recursing into a busy queue.
        return await finalizeDownload(instanceId: instanceId, bookId: info.bookId, bookDir: bookDir)
          ? .skipped : .stop
      }

      let serverURL = AppConfig.current.serverURL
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
        logger.info("✅ All pages already downloaded for book: \(info.bookId)")
        await DownloadProgressTracker.shared.updateProgress(bookId: info.bookId, value: 1.0)
        return await finalizeDownload(instanceId: instanceId, bookId: info.bookId, bookDir: bookDir)
          ? .skipped : .stop
      }

      registerBackgroundDownloadContext(
        bookId: info.bookId,
        instanceId: instanceId,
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
        guard
          let downloadURL = URL(
            string: serverURL + "/api/v1/books/\(info.bookId)/pages/\(page.number)")
        else {
          throw AppErrorType.invalidFileURL(url: "/api/v1/books/\(info.bookId)/pages/\(page.number)")
        }

        let ext = page.detectedUTType?.preferredFilenameExtension ?? "jpg"
        let destinationPath = bookDir.appendingPathComponent("page-\(page.number).\(ext)").path

        await MainActor.run {
          BackgroundDownloadManager.shared.downloadPage(
            bookId: info.bookId,
            instanceId: instanceId,
            pageNumber: page.number,
            url: downloadURL,
            destinationPath: destinationPath
          )
        }
      }
      return .started
    }

    private func scheduleBackgroundPdfDownload(
      instanceId: String,
      info: DownloadInfo,
      bookDir: URL
    ) async throws -> DownloadStartOutcome {
      let destinationURL = bookDir.appendingPathComponent(BookStorageLayout.pdfFileName)
      if FileManager.default.fileExists(atPath: destinationURL.path) {
        logger.info("✅ Background PDF already exists for book: \(info.bookId)")
        await DownloadProgressTracker.shared.updateProgress(bookId: info.bookId, value: 1.0)
        return await finalizeDownload(instanceId: instanceId, bookId: info.bookId, bookDir: bookDir)
          ? .skipped : .stop
      }

      let serverURL = AppConfig.current.serverURL
      guard let downloadURL = URL(string: serverURL + "/api/v1/books/\(info.bookId)/file") else {
        throw AppErrorType.invalidFileURL(url: "/api/v1/books/\(info.bookId)/file")
      }

      registerBackgroundDownloadContext(
        bookId: info.bookId,
        instanceId: instanceId,
        seriesTitle: info.seriesTitle,
        bookInfo: info.bookInfo,
        kind: info.kind,
        totalTasks: 1,
        completedTasks: 0
      )

      await MainActor.run {
        BackgroundDownloadManager.shared.downloadFile(
          bookId: info.bookId,
          instanceId: instanceId,
          url: downloadURL,
          destinationPath: destinationURL.path,
          reportByteProgress: true
        )
      }
      return .started
    }

    private func scheduleBackgroundImageArchiveDownload(
      instanceId: String,
      info: DownloadInfo,
      format: DownloadedImageArchiveFormat,
      bookDir: URL
    ) async throws -> DownloadStartOutcome {
      let destinationURL = bookDir.appendingPathComponent(format.fileName)
      if FileManager.default.fileExists(atPath: destinationURL.path) {
        logger.info("✅ Background image archive already exists for book: \(info.bookId)")
        try await finalizeExistingImageArchiveFile(info: info, bookDir: bookDir)
        await DownloadProgressTracker.shared.updateProgress(bookId: info.bookId, value: 1.0)
        return await finalizeDownload(instanceId: instanceId, bookId: info.bookId, bookDir: bookDir)
          ? .skipped : .stop
      }

      let serverURL = AppConfig.current.serverURL
      guard let downloadURL = URL(string: serverURL + "/api/v1/books/\(info.bookId)/file") else {
        throw AppErrorType.invalidFileURL(url: "/api/v1/books/\(info.bookId)/file")
      }

      registerBackgroundDownloadContext(
        bookId: info.bookId,
        instanceId: instanceId,
        seriesTitle: info.seriesTitle,
        bookInfo: info.bookInfo,
        kind: info.kind,
        totalTasks: 1,
        completedTasks: 0
      )

      await MainActor.run {
        BackgroundDownloadManager.shared.downloadFile(
          bookId: info.bookId,
          instanceId: instanceId,
          url: downloadURL,
          destinationPath: destinationURL.path,
          reportByteProgress: true
        )
      }
      return .started
    }

    private func scheduleBackgroundEpubDownload(
      instanceId: String,
      info: DownloadInfo,
      bookDir: URL
    ) async throws -> DownloadStartOutcome {
      let destinationURL = bookDir.appendingPathComponent(BookStorageLayout.epubFileName)
      if FileManager.default.fileExists(atPath: destinationURL.path) {
        do {
          try await BookContentStore.shared.validateEpubArchiveFile(destinationURL, bookId: info.bookId)
        } catch {
          logger.warning(
            "⚠️ Existing EPUB failed validation, removing and redownloading: \(info.bookId): \(error.diagnosticDescription)"
          )
          try? FileManager.default.removeItem(at: destinationURL)
        }
      }
      if FileManager.default.fileExists(atPath: destinationURL.path) {
        logger.info("✅ Background EPUB already exists for book: \(info.bookId)")
        await DownloadProgressTracker.shared.updateProgress(bookId: info.bookId, value: 1.0)
        return await finalizeDownload(instanceId: instanceId, bookId: info.bookId, bookDir: bookDir)
          ? .skipped : .stop
      }

      let serverURL = AppConfig.current.serverURL
      guard let downloadURL = URL(string: serverURL + "/api/v1/books/\(info.bookId)/file") else {
        throw AppErrorType.invalidFileURL(url: "/api/v1/books/\(info.bookId)/file")
      }

      registerBackgroundDownloadContext(
        bookId: info.bookId,
        instanceId: instanceId,
        seriesTitle: info.seriesTitle,
        bookInfo: info.bookInfo,
        kind: info.kind,
        totalTasks: 1,
        completedTasks: 0
      )

      await MainActor.run {
        BackgroundDownloadManager.shared.downloadEpub(
          bookId: info.bookId,
          instanceId: instanceId,
          url: downloadURL,
          destinationPath: destinationURL.path
        )
      }
      return .started
    }

    private func registerBackgroundDownloadContext(
      bookId: String,
      instanceId: String,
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
      backgroundDownloadTotalTasks[bookId] = totalTasks
      backgroundDownloadCompletedTasks[bookId] = min(max(completedTasks, 0), totalTasks)

      activeTasks[bookId] = Task {
        // Keep a placeholder task so queue state remains "active" until background callbacks finish.
        try? await Task.sleep(nanoseconds: UInt64.max)
      }
    }

    private func clearBackgroundDownloadContext(bookId: String) {
      backgroundDownloadInfo.removeValue(forKey: bookId)
      backgroundDownloadTotalTasks.removeValue(forKey: bookId)
      backgroundDownloadCompletedTasks.removeValue(forKey: bookId)
      backgroundDownloadFinalizingBooks.remove(bookId)
      liveActivityProgressSnapshots.removeValue(forKey: bookId)
    }
  #endif

  private func startForegroundDownload(
    instanceId: String, info: DownloadInfo, bookDir: URL
  ) async {
    #if os(iOS)
      foregroundDownloadInfoByBookId[info.bookId] = (instanceId: instanceId, info: info)
      await startDownloadLiveActivity(
        instanceId: instanceId, seriesTitle: info.seriesTitle, bookInfo: info.bookInfo)
    #endif

    activeTasks[info.bookId] = Task { [weak self, logger] in
      guard let self else { return }
      do {
        logger.info("⬇️ Starting download for book: \(info.bookInfo) (\(info.bookId))")

        switch info.kind {
        case .epubWebPub, .epubDivina:
          try await downloadEpub(bookId: info.bookId, kind: info.kind, to: bookDir)
        case .pdf:
          try await downloadPdfFile(bookId: info.bookId, to: bookDir)
        case .archiveImages(let format):
          try await downloadImageArchive(bookId: info.bookId, format: format, to: bookDir)
        case .pages:
          try await downloadPages(instanceId: instanceId, bookId: info.bookId, to: bookDir)
        }

        #if os(iOS)
          await self.updateDownloadLiveActivityProcessing(
            bookId: info.bookId,
            instanceId: instanceId,
            seriesTitle: info.seriesTitle,
            kind: info.kind
          )
        #endif

        // Mark complete in local database
        let didFinalize = await finalizeDownload(
          instanceId: instanceId,
          bookId: info.bookId,
          bookDir: bookDir
        )
        #if os(iOS)
          await self.finishForegroundLiveActivity(bookId: info.bookId, instanceId: instanceId)
        #endif
        guard didFinalize else { return }
        logger.info("✅ Download complete for book: \(info.bookId)")

        // Trigger next download
        await syncDownloadQueue(instanceId: instanceId)

      } catch {
        if Task.isCancelled {
          try? FileManager.default.removeItem(at: bookDir)
          logger.info("⛔ Download cancelled for book: \(info.bookId)")
        } else if self.isPermanentNotFound(error) {
          logger.info(
            "🧹 Book \(info.bookId) no longer exists on server; removing local record"
          )
          await self.removeBookAfterPermanentNotFound(bookId: info.bookId, instanceId: instanceId)
          #if os(iOS)
            await self.finishForegroundLiveActivity(bookId: info.bookId, instanceId: instanceId)
          #endif
          await syncDownloadQueue(instanceId: instanceId)
          return
        } else {
          try? FileManager.default.removeItem(at: bookDir)
          let shouldKeepPending = await self.shouldKeepPendingAfterNetworkFailure(error)
          if shouldKeepPending {
            // Keep status as pending so foreground retry can continue later,
            // but unblock any reader waiting on this attempt.
            logger.info("⚠️ Download paused due to transient network issue: \(info.bookId)")
            await self.resumeReadingWaiters(
              instanceId: instanceId,
              bookId: info.bookId,
              status: .failed(error: AppErrorType.networkUnavailable.localizedDescription)
            )
            await removeActiveTask(info.bookId)
            #if os(iOS)
              await self.finishForegroundLiveActivity(bookId: info.bookId, instanceId: instanceId)
            #endif
            if AppConfig.isOffline {
              await self.failReadingWaitersForOffline()
              await syncDownloadQueue(instanceId: instanceId)
            }
            return
          } else {
            logger.error("❌ Download failed for book \(info.bookId): \(error)")
            await persistDownloadStatus(
              bookId: info.bookId,
              instanceId: instanceId,
              status: .failed(error: error.diagnosticDescription)
            )
            await self.postDownloadProjectionDidChange(bookId: info.bookId, instanceId: instanceId)
            await self.refreshQueueStatus(instanceId: instanceId)
          }
        }
        await removeActiveTask(info.bookId)
        #if os(iOS)
          await self.finishForegroundLiveActivity(bookId: info.bookId, instanceId: instanceId)
        #endif

        // Trigger next download even on failure or cancellation
        await syncDownloadQueue(instanceId: instanceId)
      }
    }
  }

  func cancelDownload(bookId: String) async {
    let instanceId = AppConfig.current.instanceId
    await cancelDownload(bookId: bookId, instanceId: instanceId)
  }

  // MARK: - Private Helpers

  private func refreshQueueStatus(instanceId: String) async {
    guard let summary = await readQueueSummary(instanceId: instanceId) else { return }
    await MainActor.run {
      DownloadProgressTracker.shared.updateQueueStatus(
        pending: summary.pendingCount,
        failed: summary.failedCount
      )
    }
  }

  private func postDownloadProjectionDidChange(bookId: String, instanceId: String) async {
    await ContentProjectionNotifier.postBookAndSeriesDidChange(
      bookId: bookId,
      instanceId: instanceId,
      reason: .downloadStatus
    )
  }

  private func postDownloadProjectionsDidChange(bookIds: [String], instanceId: String) async {
    await ContentProjectionNotifier.postBooksAndSeriesDidChange(
      bookIds: bookIds,
      instanceId: instanceId,
      reason: .downloadStatus
    )
  }

  @discardableResult
  private func removeBookAfterPermanentNotFound(bookId: String, instanceId: String) async -> Bool {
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

  private func removeOfflineFiles(instanceId: String, bookId: String) {
    removeBookDirectory(instanceId: instanceId, bookId: bookId)

    #if os(iOS) || os(macOS)
      SpotlightIndexService.removeBook(bookId: bookId, instanceId: instanceId)
    #endif
  }

  /// Suspends in-flight downloads for the outgoing instance without changing
  /// persisted `.pending` statuses, so they resume when switching back.
  func suspendForInstanceSwitch(from instanceId: String) async {
    guard instanceId != LocalInstance.instanceId else { return }
    syncTask?.cancel()
    syncTask = nil
    for bookId in Array(activeTasks.keys) {
      removeActiveTask(bookId)
    }
    readingDownloadRequests = readingDownloadRequests.filter { $0.value.instanceId != instanceId }
    readingDownloadRequestOrder.removeAll { readingDownloadRequests[$0] == nil }
    failReadingWaitersForOffline()
  }

  private func removeActiveTask(_ bookId: String) {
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

  #if os(iOS)
    private func updateDownloadLiveActivityProgress(
      bookId: String,
      receivedBytes: Int64,
      expectedBytes: Int64?
    ) async {
      guard let expectedBytes, expectedBytes > 0 else { return }
      let progress = Double(receivedBytes) / Double(expectedBytes)
      await updateDownloadLiveActivityProgress(bookId: bookId, progress: progress)
    }

    private func updateDownloadLiveActivityProgress(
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

    private func shouldUpdateLiveActivityProgress(bookId: String, progress: Double) -> Bool {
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

    private func updateDownloadLiveActivityProcessing(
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

    private func finishForegroundLiveActivity(bookId: String, instanceId: String) async {
      foregroundDownloadInfoByBookId.removeValue(forKey: bookId)
      liveActivityProgressSnapshots.removeValue(forKey: bookId)

      guard let queue = await concludeDownloadLiveActivityIfDrained(instanceId: instanceId) else {
        return
      }

      let candidate = foregroundDownloadInfoByBookId.values.first?.info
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

    private func startDownloadLiveActivity(
      instanceId: String,
      seriesTitle: String?,
      bookInfo: String
    ) async {
      guard let queue = await readQueueSummary(instanceId: instanceId) else { return }
      await LiveActivityManager.shared.startActivity(
        seriesTitle: seriesTitle,
        bookInfo: bookInfo,
        totalBooks: queue.pendingCount + 1,
        pendingCount: queue.pendingCount,
        failedCount: queue.failedCount
      )
    }

    private func updateDownloadLiveActivity(
      instanceId: String,
      seriesTitle: String?,
      bookInfo: String,
      progress: Double
    ) async {
      guard let queue = await readQueueSummary(instanceId: instanceId) else { return }
      await LiveActivityManager.shared.updateActivity(
        seriesTitle: seriesTitle,
        bookInfo: bookInfo,
        progress: progress,
        pendingCount: queue.pendingCount,
        failedCount: queue.failedCount
      )
    }

    /// Ends the Live Activity (or leaves a failure summary) once nothing is pending.
    /// Returns the queue while downloads remain; `nil` when it drained or could not
    /// be read, so an unreadable queue never reads as finished.
    private func concludeDownloadLiveActivityIfDrained(instanceId: String) async -> DownloadQueueSummary? {
      guard let queue = await readQueueSummary(instanceId: instanceId) else { return nil }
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
  #endif

  /// Returns true when the server has confirmed the book no longer exists (HTTP 404).
  /// This happens when a file is replaced server-side and Komga issues a new book UUID,
  /// leaving the previously-cached UUID orphaned.
  private nonisolated func isPermanentNotFound(_ error: Error) -> Bool {
    if let apiError = error as? APIError, case .notFound = apiError {
      return true
    }
    return false
  }

  private nonisolated func isNetworkRelatedError(_ error: Error) -> Bool {
    if let apiError = error as? APIError {
      if case .networkError = apiError { return true }
      if case .offline = apiError { return true }
    }
    if let nsError = error as NSError?, nsError.domain == NSURLErrorDomain {
      switch nsError.code {
      case NSURLErrorNotConnectedToInternet,
        NSURLErrorTimedOut,
        NSURLErrorCannotFindHost,
        NSURLErrorCannotConnectToHost,
        NSURLErrorNetworkConnectionLost,
        NSURLErrorResourceUnavailable:
        return true
      default:
        return false
      }
    }
    return false
  }

  private func shouldKeepPendingAfterNetworkFailure(_ error: Error) async -> Bool {
    if let apiError = error as? APIError, case .noServer = apiError {
      // Instance switched or signed out mid-download: keep `.pending` so the
      // queue resumes when that server becomes active again.
      return true
    }
    guard isNetworkRelatedError(error) else { return false }
    if AppConfig.isOffline {
      return true
    }

    #if os(iOS)
      return await UIApplication.shared.applicationState == .background
    #else
      return false
    #endif
  }

  // MARK: - Background Download Handlers (iOS only)

  #if os(iOS)
    /// Track background download context per book
    private typealias BackgroundDownloadInfo = (
      instanceId: String,
      seriesTitle: String?,
      bookInfo: String,
      kind: DownloadContentKind
    )
    private var backgroundDownloadInfo: [String: BackgroundDownloadInfo] = [:]
    private var backgroundDownloadTotalTasks: [String: Int] = [:]
    private var backgroundDownloadCompletedTasks: [String: Int] = [:]
    private var backgroundDownloadFinalizingBooks: Set<String> = []
    private func handleBackgroundDownloadComplete(
      bookId: String, pageNumber: Int?, fileURL: URL
    ) async {
      let backgroundTaskId = await startBackgroundTask()
      defer {
        Task {
          await endBackgroundTask(backgroundTaskId)
        }
      }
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
          reason: "per-file completion"
        )
      }
    }

    private func handleBackgroundDownloadFailed(
      bookId: String, pageNumber: Int?, error: Error
    ) async {
      let backgroundTaskId = await startBackgroundTask()
      defer {
        Task {
          await endBackgroundTask(backgroundTaskId)
        }
      }
      _ = pageNumber

      guard let info = backgroundDownloadInfo[bookId] else {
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

      // Check if this is a network error while we're now offline
      let isNetworkError = isNetworkRelatedError(error)
      if isNetworkError && AppConfig.isOffline {
        // Network error caused offline mode switch - keep as pending for retry,
        // but unblock any reader waiting on this attempt.
        logger.info("⚠️ Background download paused due to network error: \(bookId)")
        resumeReadingWaiters(
          instanceId: info.instanceId,
          bookId: bookId,
          status: .failed(error: AppErrorType.networkUnavailable.localizedDescription)
        )
        return
      }

      if isPermanentNotFound(error) {
        logger.info("🧹 Book \(bookId) no longer exists on server; removing local record")
        await removeBookAfterPermanentNotFound(bookId: bookId, instanceId: info.instanceId)
        await syncDownloadQueue(instanceId: info.instanceId)
        return
      }

      // Mark book as failed
      logger.error("❌ Background download failed for \(bookId): \(error)")
      await persistDownloadStatus(
        bookId: bookId,
        instanceId: info.instanceId,
        status: .failed(error: error.diagnosticDescription)
      )
      await postDownloadProjectionDidChange(bookId: bookId, instanceId: info.instanceId)
      await refreshQueueStatus(instanceId: info.instanceId)

      // Cancel remaining downloads for this book
      await BackgroundDownloadManager.shared.cancelDownloads(forBookId: bookId)
      clearBackgroundDownloadContext(bookId: bookId)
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

    private func handleAllBackgroundDownloadsComplete(bookId: String) async {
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
        reason: "all-complete callback"
      )
    }

    private func finalizeBackgroundDownloadIfReady(
      bookId: String,
      info: BackgroundDownloadInfo,
      reason: String
    ) async {
      let totalTasks = backgroundDownloadTotalTasks[bookId] ?? 0
      let completedTasks = backgroundDownloadCompletedTasks[bookId] ?? 0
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
      await finalizeBackgroundBookDownload(bookId: bookId, info: info)
    }

    private func finalizeBackgroundBookDownload(
      bookId: String,
      info: BackgroundDownloadInfo
    ) async {
      defer {
        backgroundDownloadFinalizingBooks.remove(bookId)
      }
      logger.info("✅ Background downloads finished for book: \(bookId)")
      let bookDir = bookDirectory(instanceId: info.instanceId, bookId: bookId)

      let archiveFile = imageArchiveFileURL(for: info.kind, bookDir: bookDir)
      if let archiveFile, FileManager.default.fileExists(atPath: archiveFile.path) {
        let recoveryMessage = "Offline archive download is incomplete. Please retry downloading this book."

        func failArchiveValidation(_ message: String) async {
          logger.error("❌ \(message): \(bookId)")
          try? FileManager.default.removeItem(at: bookDir)
          await persistDownloadStatus(
            bookId: bookId, instanceId: info.instanceId, status: .failed(error: message))
          await postDownloadProjectionDidChange(bookId: bookId, instanceId: info.instanceId)
          clearBackgroundDownloadContext(bookId: bookId)
          removeActiveTask(bookId)
          await refreshQueueStatus(instanceId: info.instanceId)
          await syncDownloadQueue(instanceId: info.instanceId)
        }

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
          await failArchiveValidation(recoveryMessage)
          return
        }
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
            let recoveryMessage =
              "Downloaded EPUB file is corrupt or unreadable. Please retry downloading this book."
            logger.error(
              "❌ Background EPUB validation failed for book \(bookId), bookDir=\(bookDir.path), error=\(error.diagnosticDescription)"
            )
            try? FileManager.default.removeItem(at: bookDir)
            await persistDownloadStatus(
              bookId: bookId, instanceId: info.instanceId, status: .failed(error: recoveryMessage))
            await postDownloadProjectionDidChange(bookId: bookId, instanceId: info.instanceId)
            clearBackgroundDownloadContext(bookId: bookId)
            removeActiveTask(bookId)
            await refreshQueueStatus(instanceId: info.instanceId)
            await syncDownloadQueue(instanceId: info.instanceId)
            return
          }
        default:
          break
        }
      }

      // Keep EPUB files intact until the reader opens them and can show processing UI.
      if !FileManager.default.fileExists(atPath: epubFile.path),
        !hasCompletedOfflineResources(kind: info.kind, bookDir: bookDir)
      {
        switch info.kind {
        case .archiveImages, .epubWebPub, .epubDivina:
          let recoveryMessage: String
          switch info.kind {
          case .archiveImages:
            recoveryMessage = "Offline archive download is incomplete. Please retry downloading this book."
          default:
            recoveryMessage = "Offline EPUB download is incomplete. Please retry downloading this book."
          }
          logger.warning(
            "⚠️ Archive and extracted resources are both missing during background finalization for book \(bookId), bookDir=\(bookDir.path)"
          )
          await persistDownloadStatus(
            bookId: bookId,
            instanceId: info.instanceId,
            status: .failed(error: recoveryMessage)
          )
          await postDownloadProjectionDidChange(bookId: bookId, instanceId: info.instanceId)
          clearBackgroundDownloadContext(bookId: bookId)
          removeActiveTask(bookId)
          removeBookDirectoryIfEmpty(instanceId: info.instanceId, bookId: bookId)
          await refreshQueueStatus(instanceId: info.instanceId)
          await syncDownloadQueue(instanceId: info.instanceId)
          return
        default:
          break
        }
      }

      let didFinalize = await finalizeDownload(
        instanceId: info.instanceId,
        bookId: bookId,
        bookDir: bookDir
      )
      clearBackgroundDownloadContext(bookId: bookId)
      guard didFinalize else { return }
      logger.info("✅ All background downloads complete for book: \(bookId)")

      _ = await concludeDownloadLiveActivityIfDrained(instanceId: info.instanceId)

      await syncDownloadQueue(instanceId: info.instanceId)
    }
  #endif

  // MARK: - Download Logic

  @discardableResult
  private func savePageMetadataFromServer(bookId: String, bookDir: URL? = nil) async throws
    -> [BookPage]
  {
    let pages = try await BookService.getBookPages(id: bookId)
    try? await DatabaseOperator.database().updateBookPages(bookId: bookId, pages: pages)
    if let bookDir {
      try BookStorageLayout.writeArchivePagesSidecar(pages, to: bookDir)
    }

    return pages
  }

  private func saveDivinaManifestTOCFromServerIfAvailable(bookId: String) async {
    if let manifest = try? await BookService.getBookManifest(id: bookId) {
      let toc = await ReaderManifestService(bookId: bookId).parseTOC(manifest: manifest)
      try? await DatabaseOperator.database().updateBookTOC(bookId: bookId, toc: toc)
    }
  }

  private func saveDivinaManifestTOC(
    bookId: String,
    manifest: DivinaManifest
  ) async {
    let toc = await ReaderManifestService(bookId: bookId).parseTOC(manifest: manifest)
    try? await DatabaseOperator.database().updateBookTOC(bookId: bookId, toc: toc)
  }

  private func downloadImageArchive(
    bookId: String,
    format: DownloadedImageArchiveFormat,
    to bookDir: URL
  ) async throws {
    let pages = try await savePageMetadataFromServer(bookId: bookId, bookDir: bookDir)

    await DownloadProgressTracker.shared.updateProgress(bookId: bookId, value: 0.0)

    let archiveFile = bookDir.appendingPathComponent(format.fileName)
    _ = try await BookService.downloadBookFile(bookId: bookId, to: archiveFile)
    BookStorageLayout.excludeFromBackupIfNeeded(at: archiveFile)

    await DownloadProgressTracker.shared.updateProgress(bookId: bookId, value: 1.0)
    #if os(iOS)
      await updateDownloadLiveActivityProgress(
        bookId: bookId,
        progress: 1.0,
        bookInfoOverride: String(localized: "Validating offline archive...")
      )
    #endif

    try Task.checkCancellation()
    try await BookContentStore.shared.validateImageArchiveFile(archiveFile: archiveFile, pages: pages)

    await DownloadProgressTracker.shared.updateProgress(bookId: bookId, value: 1.0)
    #if os(iOS)
      await updateDownloadLiveActivityProgress(bookId: bookId, progress: 1.0)
    #endif
  }

  private func downloadEpub(
    bookId: String,
    kind: DownloadContentKind,
    to bookDir: URL
  ) async throws {
    switch kind {
    case .epubWebPub:
      try await savePageMetadataFromServer(bookId: bookId, bookDir: bookDir)
      let webPubManifest = try await BookService.getBookWebPubManifest(bookId: bookId)
      try? await DatabaseOperator.database().updateBookWebPubManifest(
        bookId: bookId,
        manifest: webPubManifest
      )
      try BookStorageLayout.writeWebPubManifestSidecar(webPubManifest, to: bookDir)
    case .epubDivina:
      let manifest = try await BookService.getBookManifest(id: bookId)
      await saveDivinaManifestTOC(bookId: bookId, manifest: manifest)
      _ = try await savePageMetadataFromServer(bookId: bookId, bookDir: bookDir)
    default:
      return
    }

    await DownloadProgressTracker.shared.updateProgress(bookId: bookId, value: 0.0)

    let epubFile = bookDir.appendingPathComponent(BookStorageLayout.epubFileName)
    _ = try await BookService.downloadBookFile(bookId: bookId, to: epubFile)
    BookStorageLayout.excludeFromBackupIfNeeded(at: epubFile)
    try await BookContentStore.shared.validateEpubArchiveFile(epubFile, bookId: bookId)

    await DownloadProgressTracker.shared.updateProgress(bookId: bookId, value: 1.0)
    #if os(iOS)
      await updateDownloadLiveActivityProgress(bookId: bookId, progress: 1.0)
    #endif
  }

  private func finalizeExistingImageArchiveFile(
    info: DownloadInfo,
    bookDir: URL
  ) async throws {
    guard case .archiveImages(let format) = info.kind else { return }
    let archiveFile = bookDir.appendingPathComponent(format.fileName)
    var pages = (try? BookStorageLayout.readArchivePagesSidecar(from: bookDir)) ?? []
    if pages.isEmpty {
      pages = (try? await DatabaseOperator.database().fetchPages(id: info.bookId)) ?? []
    }
    guard !pages.isEmpty else {
      throw AppErrorType.missingRequiredData(
        message: "Missing page metadata for offline image archive validation."
      )
    }
    try await BookContentStore.shared.validateImageArchiveFile(archiveFile: archiveFile, pages: pages)
  }

  private func downloadPdfFile(bookId: String, to bookDir: URL) async throws {
    let fileURL = bookDir.appendingPathComponent(BookStorageLayout.pdfFileName)
    _ = try await BookService.downloadBookFile(bookId: bookId, to: fileURL)
    BookStorageLayout.excludeFromBackupIfNeeded(at: fileURL)
    await DownloadProgressTracker.shared.updateProgress(bookId: bookId, value: 1.0)
    #if os(iOS)
      await updateDownloadLiveActivityProgress(bookId: bookId, progress: 1.0)
    #endif
  }

  private func hasCompletedOfflineResources(kind: DownloadContentKind, bookDir: URL) -> Bool {
    switch kind {
    case .archiveImages:
      return BookStorageLayout.existingImageArchiveFileURL(in: bookDir) != nil
        || BookStorageLayout.directoryContainsPageImages(bookDir)
    case .epubWebPub:
      return BookStorageLayout.existingEpubFileURL(in: bookDir) != nil
        || (try? BookStorageLayout.directoryContainsFiles(BookStorageLayout.webPubRootDirectoryURL(bookDir: bookDir)))
          == true
    case .epubDivina:
      return BookStorageLayout.existingEpubFileURL(in: bookDir) != nil
        || BookStorageLayout.directoryContainsPageImages(bookDir)
    default:
      return true
    }
  }

  private func imageArchiveFileURL(for kind: DownloadContentKind, bookDir: URL) -> URL? {
    guard case .archiveImages(let format) = kind else { return nil }
    return bookDir.appendingPathComponent(format.fileName)
  }

  private func downloadPages(instanceId: String, bookId: String, to bookDir: URL) async throws {
    let pages = try await savePageMetadataFromServer(bookId: bookId, bookDir: bookDir)
    await saveDivinaManifestTOCFromServerIfAvailable(bookId: bookId)

    var pagesToDownload: [BookPage] = []

    for page in pages {
      let ext = page.detectedUTType?.preferredFilenameExtension ?? "jpg"
      let destination = bookDir.appendingPathComponent("page-\(page.number).\(ext)")

      if FileManager.default.fileExists(atPath: destination.path) {
        continue
      }

      if await copyCachedPageIfAvailable(
        instanceId: instanceId,
        bookId: bookId,
        page: page,
        destination: destination
      ) {
        continue
      }

      pagesToDownload.append(page)
    }

    let total = Double(pages.count)
    var completedCount = pages.count - pagesToDownload.count
    if total > 0, completedCount > 0 {
      let progress = Double(completedCount) / total
      await DownloadProgressTracker.shared.updateProgress(bookId: bookId, value: progress)
    }

    if pagesToDownload.isEmpty {
      await DownloadProgressTracker.shared.updateProgress(bookId: bookId, value: 1.0)
      return
    }

    try await withThrowingTaskGroup(of: Void.self) { group in
      let maxConcurrent = 4
      var active = 0
      var iterator = pagesToDownload.makeIterator()

      func submitNext() {
        if let page = iterator.next() {
          let ext = page.detectedUTType?.preferredFilenameExtension ?? "jpg"
          group.addTask {
            try Task.checkCancellation()
            let fileName = "page-\(page.number).\(ext)"
            let dest = bookDir.appendingPathComponent(fileName)

            if !FileManager.default.fileExists(atPath: dest.path) {
              let (data, _) = try await BookService.getBookPage(
                bookId: bookId, page: page.number)
              try data.write(to: dest, options: [.atomic])
              BookStorageLayout.excludeFromBackupIfNeeded(at: dest)
            }
          }
          active += 1
        }
      }

      // Initial fill
      for _ in 0..<maxConcurrent {
        submitNext()
      }

      while active > 0 {
        try await group.next()
        active -= 1
        completedCount += 1

        let progress = Double(completedCount) / total

        // Update in-memory progress for UI
        await DownloadProgressTracker.shared.updateProgress(bookId: bookId, value: progress)

        submitNext()
      }
    }
  }

  private func copyCachedPageIfAvailable(
    instanceId: String,
    bookId: String,
    page: BookPage,
    destination: URL
  ) async -> Bool {
    if FileManager.default.fileExists(atPath: destination.path) {
      return true
    }

    guard
      let cachedURL = await BookContentStore.shared.cachedPageImageURL(
        instanceId: instanceId, bookId: bookId, page: page)
    else {
      return false
    }

    do {
      try FileManager.default.copyItem(at: cachedURL, to: destination)
      BookStorageLayout.excludeFromBackupIfNeeded(at: destination)
      return true
    } catch {
      logger.error("❌ Failed to copy cached page for book \(bookId) page \(page.number): \(error)")
      return false
    }
  }

  private func clearCachesAfterDownload(bookId: String, instanceId: String) async {
    await ImageCache.clearDiskCache(forBookId: bookId, instanceId: instanceId)
  }

  private func finalizeDownload(
    instanceId: String,
    bookId: String,
    bookDir: URL
  ) async -> Bool {
    let didPersist = await persistDownloadStatus(
      bookId: bookId,
      instanceId: instanceId,
      status: .downloaded,
      downloadAt: .now
    )
    await postDownloadProjectionDidChange(bookId: bookId, instanceId: instanceId)
    await refreshQueueStatus(instanceId: instanceId)
    await clearCachesAfterDownload(bookId: bookId, instanceId: instanceId)
    removeActiveTask(bookId)
    guard didPersist else {
      resumeReadingWaiters(
        instanceId: instanceId,
        bookId: bookId,
        status: .failed(
          error: String(localized: "Failed to save download status. Please try again."))
      )
      return false
    }
    scheduleDownloadedSizeUpdate(instanceId: instanceId, bookId: bookId, bookDir: bookDir)

    #if os(iOS) || os(macOS)
      let compositeId = CompositeID.generate(instanceId: instanceId, id: bookId)
      if let book = try? await DatabaseOperator.database().fetchBook(id: compositeId) {
        SpotlightIndexService.indexBook(book, instanceId: instanceId)
      }
    #endif
    return true
  }

  private func scheduleDownloadedSizeUpdate(
    instanceId: String,
    bookId: String,
    bookDir: URL
  ) {
    Task.detached {
      guard let size = try? BookStorageLayout.calculateDirectorySize(bookDir) else { return }
      await self.persistDownloadStatus(
        bookId: bookId,
        instanceId: instanceId,
        status: .downloaded,
        downloadedSize: size
      )
    }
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
