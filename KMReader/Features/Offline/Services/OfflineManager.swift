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
  /// Strict owner token of each live `activeTasks` entry (the background attempt ID or
  /// a foreground transfer token), cleared with the task so a late finalizer can tell
  /// it no longer owns the book.
  var activeTaskTokens: [String: UUID] = [:]
  /// Active-instance books whose download reset (and file cleanup) is in flight; no
  /// replacement attempt may start for them until cleanup finishes.
  var resettingBookIds: Set<String> = []
  /// Tail of the reset chain per instance. Overlapping resets run one after another,
  /// and download starts for a resetting book wait for cleanup instead of failing.
  var resetTasks: [String: Task<Void, Never>] = [:]
  /// Instances currently tearing down for a switch; new resets for them must not
  /// acquire live transfer ownership while suspension cancels it.
  var suspendingInstanceIds: Set<String> = []
  /// Books claimed for download preparation before any transfer is registered, so an
  /// instance switch cancels preparation and a second request cannot prepare twice.
  var preparingTasks: [String: Task<DownloadStartOutcome, Never>] = [:]
  /// Owning token of each in-flight preparation, so a cancelled attempt's late
  /// cleanup never clears a replacement attempt's context or task.
  var preparationTokens: [String: UUID] = [:]
  /// Session each in-flight preparation captured, so a caller never joins one whose
  /// session has already ended.
  var preparationSessions: [String: InstanceSession] = [:]
  /// The latest instance-switch teardown, so an overlapping switch or login awaits it
  /// instead of racing its background cancellations.
  var instanceSuspensionTask: Task<Void, Never>?
  /// An instance whose queue trigger arrived while another pass owned `isProcessingQueue`;
  /// the running pass starts it when it releases.
  var pendingQueueSyncInstanceId: String?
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
    var backgroundDownloadAttemptIDs: [String: UUID] = [:]
    /// Books suspended by an instance switch in this session. Late callbacks for them
    /// are ignored until a new attempt registers, so they cannot restart the queue.
    var suspendedBackgroundBookIds: Set<String> = []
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
        manager.onDownloadComplete = { [weak self] bookId, pageNumber, fileURL, attemptID in
          guard let self = self else { return }
          Task {
            await self.handleBackgroundDownloadComplete(
              bookId: bookId, pageNumber: pageNumber, fileURL: fileURL, attemptID: attemptID)
          }
        }

        manager.onDownloadFailed = { [weak self] bookId, pageNumber, error, attemptID in
          guard let self = self else { return }
          Task {
            await self.handleBackgroundDownloadFailed(
              bookId: bookId, pageNumber: pageNumber, error: error, attemptID: attemptID)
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

        manager.onAllDownloadsComplete = { [weak self] bookId, attemptID in
          guard let self = self else { return }
          Task {
            await self.handleAllBackgroundDownloadsComplete(bookId: bookId, attemptID: attemptID)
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
      let session = InstanceSession.current
      guard session.instanceId == instanceId else { return }
      try await CatalogScan.read(session: session) { scan in
        let series = try await SeriesService.getOneSeries(id: seriesId, session: session)
        try await scan.apply(to: database, series: [series])
      }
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

  /// What a failed download means for its book.
  enum DownloadFailureOutcome {
    /// The failure says nothing about the book: its server is no longer the current one, refuses
    /// the login, asks to slow down, or doesn't answer at all.
    case keepPending
    /// The server answers and no longer has the book.
    case remove
    /// The book can't be downloaded, although the server answers and still lists it.
    case fail
  }

  func failureOutcome(
    after error: Error, instanceId: String, bookId: String
  ) async -> DownloadFailureOutcome {
    guard instanceId == AppConfig.current.instanceId, !AppConfig.isOffline else {
      return .keepPending
    }
    switch error {
    case is CancellationError, APIError.networkError(AppErrorType.networkCancelled, url: _):
      // The request's session was replaced (e.g. an endpoint switch on this same server):
      // keep the book and its partial files queued instead of failing it.
      return .keepPending
    case APIError.offline, APIError.noServer, APIError.unauthorized, APIError.tooManyRequests:
      return .keepPending
    case is APIError, is URLError:
      let isMissing = await isBookMissing(after: error, bookId: bookId)
      guard await isServerAnswering(), instanceId == AppConfig.current.instanceId else {
        return .keepPending
      }
      return isMissing ? .remove : .fail
    default:
      return .fail
    }
  }

  /// Whether the book's own record is gone too. This happens when a file is replaced server-side
  /// and Komga issues a new book UUID, leaving the previously-cached UUID orphaned. The 404 of a
  /// file or page doesn't prove it: Komga also sends that for a listed book whose file is missing.
  private func isBookMissing(after error: Error, bookId: String) async -> Bool {
    guard case APIError.notFound = error else { return false }
    do {
      _ = try await BookService.getBook(id: bookId)
      return false
    } catch APIError.notFound {
      return true
    } catch {
      return false
    }
  }

  /// One failed request can't tell a missing or broken book from a stopped server, since a proxy
  /// may answer in its place, even with "not found" for everything. Uses the stateless endpoint
  /// probe so polling never triggers re-login, failover, or offline tracking.
  func isServerAnswering() async -> Bool {
    let current = AppConfig.current
    let status = await ServerEndpointProbeService.probe(
      endpoint: current.endpoint,
      authToken: current.authToken,
      authMethod: current.authMethod,
      sessionToken: current.authMethod == .apiKey ? current.sessionToken : nil,
      timeout: AppConfig.authTimeout
    )
    if case .reachable = status { return true }
    return false
  }

  /// Leaves the book queued after a failure that wasn't its own, and the queue waiting.
  func keepPending(bookId: String, instanceId: String, after error: Error) async {
    logger.info("⏸️ Download waits for the server: \(bookId): \(error)")
    await releaseAsPending(
      bookId: bookId, instanceId: instanceId,
      readerStatus: .failed(error: error.diagnosticDescription))

    // A download of the previous server can still fail after a switch.
    guard instanceId == AppConfig.current.instanceId else { return }
    failReadingWaitersForOffline()
    resumeWhenServerAnswers(instanceId: instanceId)
  }

  /// Frees the queue slot of a stopped download whose book stays queued: the status stays
  /// `.pending` and finished files stay on disk. A reader waiting for the book gets
  /// `readerStatus`; `.pending` makes it ask for the book again.
  func releaseAsPending(bookId: String, instanceId: String, readerStatus: DownloadStatus) async {
    #if os(iOS)
      clearBackgroundDownloadContext(bookId: bookId)
      await endDownloadLiveActivity(instanceId: instanceId)
    #endif
    removeActiveTask(bookId)
    removeBookDirectoryIfEmpty(instanceId: instanceId, bookId: bookId)
    resumeReadingWaiters(instanceId: instanceId, bookId: bookId, status: readerStatus)
    await refreshQueueStatus(instanceId: instanceId)
  }
}
