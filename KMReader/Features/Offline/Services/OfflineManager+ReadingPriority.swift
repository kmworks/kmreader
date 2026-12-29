//
// OfflineManager+ReadingPriority.swift
//

import Combine
import Foundation
import OSLog
import UniformTypeIdentifiers

#if os(iOS)
  import UIKit
#endif

/// Reader-priority download requests and continuation waiters.
extension OfflineManager {
  func readingWaiterKey(instanceId: String, bookId: String) -> String {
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

  func startReadingDownloadIfNeeded(instanceId: String, info: DownloadInfo) async {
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
  /// connectivity while offline, or for a server that doesn't answer. Persisted
  /// statuses stay `.pending` so queued downloads still resume automatically.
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

  func removeReadingWaiter(key: String, waiterID: UUID) {
    guard let continuation = readingDownloadWaiters[key]?.removeValue(forKey: waiterID) else {
      return
    }
    if readingDownloadWaiters[key]?.isEmpty == true {
      readingDownloadWaiters.removeValue(forKey: key)
    }
    continuation.resume(returning: .notDownloaded)
  }

  func resumeReadingWaiters(instanceId: String, bookId: String, status: DownloadStatus) {
    let key = readingWaiterKey(instanceId: instanceId, bookId: bookId)
    guard let waiters = readingDownloadWaiters.removeValue(forKey: key) else { return }
    for (_, continuation) in waiters {
      continuation.resume(returning: status)
    }
  }

  /// IDs of the readers currently waiting on a book, for resuming only them later.
  func readingWaiterIDs(instanceId: String, bookId: String) -> Set<UUID> {
    let key = readingWaiterKey(instanceId: instanceId, bookId: bookId)
    return readingDownloadWaiters[key].map { Set($0.keys) } ?? []
  }

  /// Resumes only the given waiters, leaving any reader that registered later waiting.
  func resumeReadingWaiters(
    instanceId: String, bookId: String, waiterIDs: Set<UUID>, status: DownloadStatus
  ) {
    guard !waiterIDs.isEmpty else { return }
    let key = readingWaiterKey(instanceId: instanceId, bookId: bookId)
    guard var waiters = readingDownloadWaiters[key] else { return }
    for id in waiterIDs {
      waiters.removeValue(forKey: id)?.resume(returning: status)
    }
    readingDownloadWaiters[key] = waiters.isEmpty ? nil : waiters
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

  func addReadingDownloadRequest(instanceId: String, info: DownloadInfo) {
    if readingDownloadRequests[info.bookId] == nil {
      readingDownloadRequestOrder.append(info.bookId)
    }
    readingDownloadRequests[info.bookId] = (instanceId: instanceId, info: info)
  }

  func removeReadingDownloadRequest(bookId: String) {
    readingDownloadRequests.removeValue(forKey: bookId)
    readingDownloadRequestOrder.removeAll { $0 == bookId }
  }

  func startNextReadingDownload(instanceId: String) async -> Bool {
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
}
