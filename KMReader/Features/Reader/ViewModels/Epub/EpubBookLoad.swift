#if os(iOS) || os(macOS)
  import Foundation
  import Observation

  /// One opening owns its session and loading UI through metadata, download and restoration.
  @MainActor
  @Observable
  final class EpubBookLoad {
    let session = InstanceSession.current
    var stage: LoadingStage = .fetchingMetadata
    private(set) var downloadProgress = 0.0
    private(set) var downloadBytesReceived: Int64 = 0
    private(set) var downloadBytesExpected: Int64?
    private var downloadingBookId: String?

    @ObservationIgnored private var isCancelled = false

    var isActive: Bool { !isCancelled && stage != .idle && session.isActive && !Task.isCancelled }

    // Keep the last loading frame visible if the reader closes during preparation.
    func cancel() {
      isCancelled = true
      downloadingBookId = nil
    }

    func updateDownloadProgress(notification: Notification) {
      guard let progressKey = notification.userInfo?[DownloadProgressUserInfo.itemKey] as? String else { return }
      guard progressKey == downloadingBookId else { return }

      let expected = notification.userInfo?[DownloadProgressUserInfo.expectedKey] as? Int64
      let received = notification.userInfo?[DownloadProgressUserInfo.receivedKey] as? Int64 ?? 0

      if let expected, expected > 0 {
        updateDownloadProgress(
          Double(received) / Double(expected),
          receivedBytes: received,
          expectedBytes: expected
        )
      } else {
        updateDownloadProgress(0.0, receivedBytes: received, expectedBytes: expected)
      }
    }

    func ensureOfflineReady(downloadInfo: DownloadInfo) async throws {
      let instanceId = session.instanceId
      let status = await OfflineManager.shared.getDownloadStatus(bookId: downloadInfo.bookId, instanceId: instanceId)
      if case .downloaded = status {
        return
      }
      if await BookContentStore.shared.isLocallyReadable(
        instanceId: instanceId, bookId: downloadInfo.bookId)
      {
        return
      }

      if session.isLocal {
        let mapping = await DatabaseOperator.databaseIfConfigured()?.fetchLocalBookFile(
          instanceId: instanceId, bookId: downloadInfo.bookId)
        if let libraryId = mapping?.libraryId,
          libraryId != LocalInstance.defaultLibraryId
        {
          throw AppErrorType.operationFailed(
            message: String(
              localized: "Local book file is unavailable. Reconnect the linked folder and rescan the library."))
        }
        throw AppErrorType.fileNotFound(path: mapping?.relativePath ?? downloadInfo.bookId)
      }
      if AppConfig.isOffline {
        throw AppErrorType.networkUnavailable
      }
      guard AppConfig.capabilities.canDownload(downloadInfo.kind) else {
        throw AppErrorType.downloadPermissionRequired
      }

      guard isActive else { throw CancellationError() }
      downloadingBookId = downloadInfo.bookId
      defer { downloadingBookId = nil }
      stage = .downloading
      updateDownloadProgress(0.0, receivedBytes: 0, expectedBytes: nil)

      let progressTask = Task { [weak self] in
        let stream = DownloadProgressTracker.shared.progressStream(for: downloadInfo.bookId)
        for await progress in stream {
          guard let self, self.isActive else { return }
          self.updateDownloadProgress(progress)
          if progress >= 1 {
            self.stage = .finalizingOfflineDownload
          }
        }
      }
      defer { progressTask.cancel() }

      try await OfflineManager.shared.ensureReadableForReading(
        instanceId: instanceId, info: downloadInfo)
      guard isActive else { throw CancellationError() }
      updateDownloadProgress(1.0)
    }

    private func updateDownloadProgress(
      _ progress: Double,
      receivedBytes: Int64? = nil,
      expectedBytes: Int64? = nil
    ) {
      let displayProgress = ReaderLoadingProgress.displayValue(for: progress)
      let progressChanged = downloadProgress != displayProgress
      if progressChanged {
        downloadProgress = displayProgress
      }
      if receivedBytes != nil || expectedBytes != nil {
        updateDownloadBytesIfNeeded(
          received: receivedBytes ?? downloadBytesReceived,
          expected: expectedBytes,
          progressChanged: progressChanged
        )
      }
    }

    private func updateDownloadBytesIfNeeded(
      received: Int64,
      expected: Int64?,
      progressChanged: Bool
    ) {
      guard downloadBytesReceived != received || downloadBytesExpected != expected else { return }
      guard
        expected == nil || progressChanged || downloadBytesReceived == 0 || downloadBytesExpected != expected
      else { return }
      downloadBytesReceived = received
      downloadBytesExpected = expected
    }

  }
#endif
