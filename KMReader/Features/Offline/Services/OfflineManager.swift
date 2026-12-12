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
  typealias BackgroundTaskID = UIBackgroundTaskIdentifier
#else
  typealias BackgroundTaskID = Int
#endif

/// Actor for managing offline book downloads with proper thread isolation.
/// Download status is persisted in the local database via KomgaBook.downloadStatus.
/// Progress is tracked via DownloadProgressTracker for UI display.
@globalActor
actor OfflineManager {
  static let shared = OfflineManager()

  // Stored state stays on the main actor declaration; behavior is split across
  // +Queue, +ReadingPriority, +Transfers, +BackgroundTransfers, +Deletion, and +Cleanup.
  var activeTasks: [String: Task<Void, Never>] = [:]
  var readingDownloadRequests: [String: (instanceId: String, info: DownloadInfo)] = [:]
  var readingDownloadRequestOrder: [String] = []
  var readingDownloadWaiters: [String: [UUID: CheckedContinuation<DownloadStatus, Never>]] = [:]
  var syncTask: Task<Void, Never>?
  var syncTaskID: UUID?
  var isProcessingQueue = false
  /// Deletions staged behind an undo toast stay fully intact until the toast settles;
  /// the Offline pages filter these books out so rows look removed immediately.
  var pendingDeletions: [UUID: PendingDownloadDeletion] = [:]

  let logger = AppLogger(.offline)

  #if os(iOS)
    var foregroundDownloadInfoByBookId: [String: (instanceId: String, info: DownloadInfo)] = [:]
    var liveActivityProgressSnapshots: [String: (progress: Double, updatedAt: Date)] = [:]

    /// Track background download context per book
    typealias BackgroundDownloadInfo = (
      instanceId: String,
      seriesTitle: String?,
      bookInfo: String,
      kind: DownloadContentKind
    )
    var backgroundDownloadInfo: [String: BackgroundDownloadInfo] = [:]
    var backgroundDownloadTotalTasks: [String: Int] = [:]
    var backgroundDownloadCompletedTasks: [String: Int] = [:]
    var backgroundDownloadFinalizingBooks: Set<String> = []
  #endif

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
    func setupBackgroundDownloadCallbacks() async {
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

  func bookDirectory(instanceId: String, bookId: String) -> URL {
    BookStorageLayout.bookDirectory(instanceId: instanceId, bookId: bookId)
  }

  /// Removes the book's offline directory if present. Never creates it.
  func removeBookDirectory(instanceId: String, bookId: String) {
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
  func removeBookDirectoryIfEmpty(instanceId: String, bookId: String) {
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

  nonisolated func canStartDownload(
    instanceId: String, kind: DownloadContentKind? = nil
  ) -> Bool {
    guard instanceId != LocalInstance.instanceId, !AppConfig.current.isLocal else { return false }
    let capabilities = AppConfig.capabilities
    if let kind {
      return capabilities.canDownload(kind)
    }
    return capabilities.canReadOnline
  }

  nonisolated func permissionError(for kind: DownloadContentKind? = nil) -> AppErrorType {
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
  func readDownloadStatus(bookId: String, instanceId: String) async -> DownloadStatus? {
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
  func persistDownloadStatus(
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
  func readQueueSummary(instanceId: String) async -> DownloadQueueSummary? {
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

  /// series browse and series download rollups need; backfill it from the server.
  func ensureSeriesRow(instanceId: String, bookId: String) async {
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

  func refreshQueueStatus(instanceId: String) async {
    guard let summary = await readQueueSummary(instanceId: instanceId) else { return }
    await MainActor.run {
      DownloadProgressTracker.shared.updateQueueStatus(
        pending: summary.pendingCount,
        failed: summary.failedCount
      )
    }
  }

  func postDownloadProjectionDidChange(bookId: String, instanceId: String) async {
    await ContentProjectionNotifier.postBookAndSeriesDidChange(
      bookId: bookId,
      instanceId: instanceId,
      reason: .downloadStatus
    )
  }

  func postDownloadProjectionsDidChange(bookIds: [String], instanceId: String) async {
    await ContentProjectionNotifier.postBooksAndSeriesDidChange(
      bookIds: bookIds,
      instanceId: instanceId,
      reason: .downloadStatus
    )
  }

  /// Returns true when the server has confirmed the book no longer exists (HTTP 404).
  /// This happens when a file is replaced server-side and Komga issues a new book UUID,
  /// leaving the previously-cached UUID orphaned.
  nonisolated func isPermanentNotFound(_ error: Error) -> Bool {
    if let apiError = error as? APIError, case .notFound = apiError {
      return true
    }
    return false
  }

  nonisolated func isNetworkRelatedError(_ error: Error) -> Bool {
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

  func shouldKeepPendingAfterNetworkFailure(_ error: Error) async -> Bool {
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
}
