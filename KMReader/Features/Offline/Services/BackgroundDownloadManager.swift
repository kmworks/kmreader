//
// BackgroundDownloadManager.swift
//
//

import Foundation
import OSLog

#if os(iOS) || os(macOS)

  /// Information about a download task, persisted to UserDefaults for session reconnection
  struct BackgroundDownloadTaskInfo: Codable {
    let bookId: String
    let instanceId: String
    let pageNumber: Int?  // nil for file/resource downloads
    let isEpub: Bool
    let destinationPath: String
    /// Submission attempt that started this task; nil for tasks persisted by older builds.
    let attemptID: UUID?
  }

  /// Manages background downloads that continue when app is backgrounded
  final class BackgroundDownloadManager: NSObject {
    static let shared = BackgroundDownloadManager()

    private let logger = AppLogger(.offline)
    private let sessionIdentifier = "com.kmreader.offline.background"

    /// Completion handler provided by iOS when app is woken for background events
    var backgroundCompletionHandler: (() -> Void)?

    /// Track active download tasks by task identifier
    private var activeTasks: [Int: BackgroundDownloadTaskInfo] = [:]

    /// Tasks restored from a previous launch. Nothing in this process owns their
    /// transfers, so a fresh attempt for the same instance and book cancels them.
    private var restoredTaskIdentifiers: Set<Int> = []

    /// Current submission attempt per book. Cancelling clears it so a page loop
    /// that is still submitting stops instead of starting transfers nobody owns.
    private var activeAttemptByBook: [String: UUID] = [:]

    /// Callbacks for download completion
    var onDownloadComplete: ((String, Int?, URL, UUID?) -> Void)?  // bookId, pageNumber?, fileURL, attemptID?
    var onDownloadFailed: ((String, Int?, Error, UUID?) -> Void)?  // bookId, pageNumber?, error, attemptID?
    var onDownloadProgress: ((String, Int64, Int64?) -> Void)?  // bookId, received, expected
    var onAllDownloadsComplete: ((String, UUID?) -> Void)?  // bookId, attemptID?

    private lazy var backgroundSession: URLSession = {
      let config = URLSessionConfiguration.background(withIdentifier: sessionIdentifier)
      config.isDiscretionary = false  // download immediately, not when optimal
      config.sessionSendsLaunchEvents = true  // wake app on completion
      config.allowsCellularAccess = true
      config.httpMaximumConnectionsPerHost = 3

      return URLSession(configuration: config, delegate: self, delegateQueue: nil)
    }()

    private override init() {
      super.init()
      loadTaskInfo()
    }

    // MARK: - Public API

    /// Reconnect to the background session after app relaunch
    func reconnectSession() {
      // Accessing backgroundSession triggers the lazy initialization
      // which reconnects to the background session
      _ = backgroundSession
      logger.info("🔄 Reconnected to background session")
    }

    /// Opens a new submission attempt for a book, replacing any earlier one.
    func beginAttempt(forBookId bookId: String) -> UUID {
      let attemptID = UUID()
      activeAttemptByBook[bookId] = attemptID
      return attemptID
    }

    /// Start a background download for an EPUB file
    func downloadEpub(
      bookId: String,
      session: InstanceSession,
      attemptID: UUID,
      path: String,
      destinationPath: String
    ) {
      downloadFile(
        bookId: bookId,
        session: session,
        attemptID: attemptID,
        path: path,
        destinationPath: destinationPath,
        reportByteProgress: true
      )
    }

    /// Start a background download for any single file resource, by server-relative path.
    func downloadFile(
      bookId: String,
      session: InstanceSession,
      attemptID: UUID,
      path: String,
      destinationPath: String,
      reportByteProgress: Bool
    ) {
      startDownload(
        bookId: bookId,
        session: session,
        attemptID: attemptID,
        pageNumber: nil,
        path: path,
        destinationPath: destinationPath,
        reportByteProgress: reportByteProgress,
        logAsInfo: reportByteProgress
      )
    }

    /// Start a background download for a page image, by server-relative path.
    func downloadPage(
      bookId: String,
      session: InstanceSession,
      attemptID: UUID,
      pageNumber: Int,
      path: String,
      destinationPath: String
    ) {
      startDownload(
        bookId: bookId,
        session: session,
        attemptID: attemptID,
        pageNumber: pageNumber,
        path: path,
        destinationPath: destinationPath,
        reportByteProgress: false,
        logAsInfo: false
      )
    }

    private func startDownload(
      bookId: String,
      session: InstanceSession,
      attemptID: UUID,
      pageNumber: Int?,
      path: String,
      destinationPath: String,
      reportByteProgress: Bool,
      logAsInfo: Bool
    ) {
      guard activeAttemptByBook[bookId] == attemptID else { return }
      // URL, custom headers, and credentials are all built here from one resolved
      // session, so an endpoint or server switch never mixes one server's URL with
      // another's secrets.
      guard let active = try? session.requireLatestActive(), !active.isLocal else {
        onDownloadFailed?(bookId, pageNumber, CancellationError(), attemptID)
        return
      }
      guard AppConfig.capabilities.canReadOnline else {
        onDownloadFailed?(bookId, pageNumber, AppErrorType.downloadPermissionRequired, attemptID)
        return
      }
      guard let url = URL(string: active.route.serverURL + path) else {
        onDownloadFailed?(bookId, pageNumber, AppErrorType.invalidFileURL(url: path), attemptID)
        return
      }
      var request = URLRequest(url: url)
      APIClient.applyCustomHeaders(active.route.customHeaders, to: &request)
      addAuthHeaders(to: &request, session: active)

      let task = backgroundSession.downloadTask(with: request)
      task.taskDescription = destinationPath
      let taskInfo = BackgroundDownloadTaskInfo(
        bookId: bookId,
        instanceId: active.instanceId,
        pageNumber: pageNumber,
        isEpub: reportByteProgress,
        destinationPath: destinationPath,
        attemptID: attemptID
      )

      activeTasks[task.taskIdentifier] = taskInfo
      saveTaskInfo()

      if logAsInfo {
        logger.info("⬇️ Starting background file download for book: \(bookId)")
      } else if let pageNumber {
        logger.debug("⬇️ Starting background page download: \(bookId) page \(pageNumber)")
      } else {
        logger.debug("⬇️ Starting background resource download for book: \(bookId)")
      }
      task.resume()
    }

    /// Cancel all downloads for a specific book. Its callbacks stop once this returns, so the
    /// book can be started again.
    func cancelDownloads(forBookId bookId: String) async {
      // Revoke publication rights synchronously before awaiting the session, so a late
      // completion can never publish while (or after) cleanup removes files.
      activeAttemptByBook.removeValue(forKey: bookId)
      let revokedIDs = Set(activeTasks.compactMap { $0.value.bookId == bookId ? $0.key : nil })
      for id in revokedIDs {
        activeTasks.removeValue(forKey: id)
        restoredTaskIdentifiers.remove(id)
      }
      saveTaskInfo()
      for task in await backgroundSession.allTasks where revokedIDs.contains(task.taskIdentifier) {
        task.cancel()
      }
      logger.info("⛔ Cancelled all background downloads for book: \(bookId)")
    }

    /// Cancel all active downloads. Their callbacks stop once this returns.
    func cancelAllDownloads() async {
      for task in await backgroundSession.allTasks {
        task.cancel()
      }
      activeAttemptByBook.removeAll()
      activeTasks.removeAll()
      restoredTaskIdentifiers.removeAll()
      saveTaskInfo()
      logger.info("⛔ Cancelled all background downloads")
    }

    /// Cancels transfers restored from a previous launch for this instance and book.
    /// Transfers started in this launch belong to a live attempt and are left alone.
    func cancelRestoredDownloads(instanceId: String, bookId: String) async {
      await cancelRestoredTasks { $0.instanceId == instanceId && $0.bookId == bookId }
    }

    /// Cancels every transfer restored from a previous launch for `instanceId`.
    func cancelRestoredDownloads(forInstanceId instanceId: String) async {
      await cancelRestoredTasks { $0.instanceId == instanceId }
    }

    private func cancelRestoredTasks(matching predicate: (BackgroundDownloadTaskInfo) -> Bool) async {
      // Revoke tracking before awaiting the session: a transfer whose file is already
      // staged may be absent from `allTasks` while its completion callback is pending,
      // and its stale entry must not authorize publication.
      let revokedIDs = Set(
        restoredTaskIdentifiers.filter { id in
          guard let info = activeTasks[id] else { return false }
          return predicate(info)
        }
      )
      guard !revokedIDs.isEmpty else { return }
      for id in revokedIDs {
        activeTasks.removeValue(forKey: id)
        restoredTaskIdentifiers.remove(id)
      }
      saveTaskInfo()
      for task in await backgroundSession.allTasks where revokedIDs.contains(task.taskIdentifier) {
        task.cancel()
      }
      logger.info("⛔ Cancelled \(revokedIDs.count) restored background download(s)")
    }

    /// Check if there are active downloads for a book
    func hasActiveDownloads(forBookId bookId: String) -> Bool {
      activeTasks.values.contains { $0.bookId == bookId }
    }

    // MARK: - Private Helpers

    private func addAuthHeaders(to request: inout URLRequest, session: InstanceSession) {
      // Send both credentials: the server prefers the session token while it
      // is valid (avoiding per-request API key authentication activity) and
      // falls back to the API key, which never expires. Password logins only
      // have the session token; an expired session fails the task (caught by
      // status validation) until the next foreground refresh.
      let sessionToken = session.sessionToken
      if !sessionToken.isEmpty {
        request.setValue(sessionToken, forHTTPHeaderField: "X-Auth-Token")
      }
      if session.route.authMethod == .apiKey, !session.route.authToken.isEmpty {
        request.setValue(session.route.authToken, forHTTPHeaderField: "X-API-Key")
      }
    }

    /// Map a non-2xx download response to an error instead of saving the body
    /// as the downloaded file.
    private nonisolated func httpStatusError(for task: URLSessionDownloadTask) -> Error? {
      guard let httpResponse = task.response as? HTTPURLResponse,
        !(200...299).contains(httpResponse.statusCode)
      else { return nil }
      let urlString = task.originalRequest?.url?.absoluteString ?? ""
      let code = httpResponse.statusCode
      let message = HTTPURLResponse.localizedString(forStatusCode: code)
      switch code {
      case 401:
        return APIError.unauthorized(url: urlString)
      case 403:
        return APIError.forbidden(message: message, url: urlString, response: nil, request: nil)
      case 404:
        return APIError.notFound(message: message, url: urlString, response: nil, request: nil)
      case 429:
        return APIError.tooManyRequests(
          message: message, url: urlString, response: nil, request: nil)
      case 500...599:
        return APIError.serverError(
          code: code, message: message, url: urlString, response: nil, request: nil)
      default:
        return APIError.httpError(
          code: code, message: message, url: urlString, response: nil, request: nil)
      }
    }

    private func saveTaskInfo() {
      let encoder = JSONEncoder()
      if let data = try? encoder.encode(activeTasks) {
        AppConfig.backgroundDownloadTasksData = data
      }
    }

    private func loadTaskInfo() {
      guard let data = AppConfig.backgroundDownloadTasksData,
        let tasks = try? JSONDecoder().decode([Int: BackgroundDownloadTaskInfo].self, from: data)
      else {
        return
      }
      activeTasks = tasks
      restoredTaskIdentifiers = Set(tasks.keys)
      logger.info("📂 Loaded \(tasks.count) pending background download tasks")
    }

    nonisolated private func moveDownloadedFile(from location: URL, to destinationURL: URL)
      -> Error?
    {
      let destinationDir = destinationURL.deletingLastPathComponent()

      do {
        // Create directory if needed
        if !FileManager.default.fileExists(atPath: destinationDir.path) {
          try FileManager.default.createDirectory(
            at: destinationDir, withIntermediateDirectories: true)
        }
        Self.excludeFromBackupIfNeeded(at: destinationDir)

        // Remove existing file if present
        if FileManager.default.fileExists(atPath: destinationURL.path) {
          try FileManager.default.removeItem(at: destinationURL)
        }

        // Move downloaded file
        try FileManager.default.moveItem(at: location, to: destinationURL)
        Self.excludeFromBackupIfNeeded(at: destinationURL)
        return nil
      } catch {
        return error
      }
    }

    nonisolated private static func excludeFromBackupIfNeeded(at url: URL) {
      var values = URLResourceValues()
      values.isExcludedFromBackup = true
      var target = url
      try? target.setResourceValues(values)
    }

    /// Removes empty directories above `fileURL`, stopping at the app's support directory.
    nonisolated private static func pruneEmptyAncestorDirectories(of fileURL: URL) {
      guard let stopURL = try? AppStorageDirectory.supportDirectory() else { return }
      let fm = FileManager.default
      let stopPath = stopURL.standardizedFileURL.path
      var current = fileURL.deletingLastPathComponent().standardizedFileURL
      while current.path != stopPath, current.path.hasPrefix(stopPath + "/") {
        guard let contents = try? fm.contentsOfDirectory(atPath: current.path), contents.isEmpty
        else { return }
        try? fm.removeItem(at: current)
        current = current.deletingLastPathComponent()
      }
    }

    /// Unique staging sibling of `destinationURL`, so an untracked task's late file
    /// never lands on (or deletes) content owned by a replacement attempt.
    nonisolated private static func stagingURL(for destinationURL: URL) -> URL {
      destinationURL.deletingLastPathComponent()
        .appendingPathComponent(".\(destinationURL.lastPathComponent).\(UUID().uuidString).part")
    }

    private func handleDownloadCompletion(
      taskIdentifier: Int,
      stagedURL: URL,
      destinationURL: URL,
      moveError: Error?
    ) {
      guard let taskInfo = activeTasks[taskIdentifier] else {
        logger.warning("⚠️ Completed download for unknown task: \(taskIdentifier)")
        // The task is no longer tracked (cancelled or reset): drop only its own
        // staged file, never the shared destination.
        try? FileManager.default.removeItem(at: stagedURL)
        Self.pruneEmptyAncestorDirectories(of: stagedURL)
        return
      }

      // Publish to the destination only now that the task is known to still be tracked.
      let publishError =
        moveError
        ?? (stagedURL == destinationURL ? nil : moveDownloadedFile(from: stagedURL, to: destinationURL))

      if let publishError {
        logger.error(
          "❌ Failed to move downloaded file: \(publishError.localizedDescription)")
        try? FileManager.default.removeItem(at: stagedURL)
        onDownloadFailed?(taskInfo.bookId, taskInfo.pageNumber, publishError, taskInfo.attemptID)
      } else {
        if let pageNumber = taskInfo.pageNumber {
          logger.debug("✅ Background page download complete: \(taskInfo.bookId) page \(pageNumber)")
        } else if taskInfo.isEpub {
          logger.info("✅ Background file download complete: \(taskInfo.bookId)")
        } else {
          logger.debug("✅ Background resource download complete: \(taskInfo.bookId)")
        }
        onDownloadComplete?(taskInfo.bookId, taskInfo.pageNumber, destinationURL, taskInfo.attemptID)
      }

      // Remove from active tasks
      activeTasks.removeValue(forKey: taskIdentifier)
      restoredTaskIdentifiers.remove(taskIdentifier)
      saveTaskInfo()

      // Check if all downloads for this book are complete
      if !hasActiveDownloads(forBookId: taskInfo.bookId) {
        onAllDownloadsComplete?(taskInfo.bookId, taskInfo.attemptID)
      }
    }

    private func handleDownloadError(taskIdentifier: Int, error: Error) {
      guard let taskInfo = activeTasks[taskIdentifier] else {
        return
      }

      logger.error(
        "❌ Background download failed for \(taskInfo.bookId): \(error.localizedDescription)")

      onDownloadFailed?(taskInfo.bookId, taskInfo.pageNumber, error, taskInfo.attemptID)

      activeTasks.removeValue(forKey: taskIdentifier)
      restoredTaskIdentifiers.remove(taskIdentifier)
      saveTaskInfo()
    }
  }

  // MARK: - URLSessionDownloadDelegate

  extension BackgroundDownloadManager: URLSessionDownloadDelegate {

    nonisolated func urlSession(
      _ session: URLSession,
      task: URLSessionTask,
      willPerformHTTPRedirection response: HTTPURLResponse,
      newRequest request: URLRequest,
      completionHandler: @escaping (URLRequest?) -> Void
    ) {
      completionHandler(
        CustomHeaderRedirectDelegate.strippingSensitiveHeaders(
          from: request,
          originalURL: task.originalRequest?.url))
    }

    nonisolated func urlSession(
      _ session: URLSession,
      downloadTask: URLSessionDownloadTask,
      didFinishDownloadingTo location: URL
    ) {
      // Reject error responses before accepting the body as the downloaded file.
      if let statusError = httpStatusError(for: downloadTask) {
        try? FileManager.default.removeItem(at: location)
        Task { @MainActor in
          self.handleDownloadError(
            taskIdentifier: downloadTask.taskIdentifier, error: statusError)
        }
        return
      }

      // Move the temp file before returning; iOS can purge it after this delegate finishes.
      guard let destinationPath = downloadTask.taskDescription, !destinationPath.isEmpty else {
        let error = AppErrorType.missingRequiredData(
          message: "Missing destination path for download task."
        )
        Task { @MainActor in
          self.handleDownloadCompletion(
            taskIdentifier: downloadTask.taskIdentifier,
            stagedURL: location,
            destinationURL: location,
            moveError: error
          )
        }
        return
      }

      let destinationURL = URL(fileURLWithPath: destinationPath)
      let stagedURL = Self.stagingURL(for: destinationURL)
      let moveError = moveDownloadedFile(from: location, to: stagedURL)

      Task { @MainActor in
        self.handleDownloadCompletion(
          taskIdentifier: downloadTask.taskIdentifier,
          stagedURL: stagedURL,
          destinationURL: destinationURL,
          moveError: moveError
        )
      }
    }

    nonisolated func urlSession(
      _ session: URLSession,
      task: URLSessionTask,
      didCompleteWithError error: Error?
    ) {
      Task { @MainActor in
        if let error = error {
          self.handleDownloadError(taskIdentifier: task.taskIdentifier, error: error)
        }
      }
    }

    nonisolated func urlSession(
      _ session: URLSession,
      downloadTask: URLSessionDownloadTask,
      didWriteData bytesWritten: Int64,
      totalBytesWritten: Int64,
      totalBytesExpectedToWrite: Int64
    ) {
      Task { @MainActor in
        guard let taskInfo = self.activeTasks[downloadTask.taskIdentifier] else { return }

        // Only update byte progress for single-file downloads.
        // Multi-file downloads are tracked by completed count in OfflineManager.
        if taskInfo.isEpub, totalBytesExpectedToWrite > 0 {
          let progress = Double(totalBytesWritten) / Double(totalBytesExpectedToWrite)
          DownloadProgressTracker.shared.updateProgress(bookId: taskInfo.bookId, value: progress)
          self.onDownloadProgress?(
            taskInfo.bookId,
            totalBytesWritten,
            totalBytesExpectedToWrite
          )
        }
      }
    }

    nonisolated func urlSessionDidFinishEvents(forBackgroundURLSession session: URLSession) {
      // Called when all background session events have been delivered
      Task { @MainActor in
        if let handler = self.backgroundCompletionHandler {
          handler()
          self.backgroundCompletionHandler = nil
          self.logger.info("✅ All background session events finished")
        }
      }
    }
  }

#endif
