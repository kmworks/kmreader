//
// ReaderProgressDispatchService.swift
//
//

import Foundation

actor ReaderProgressDispatchService {
  static let shared = ReaderProgressDispatchService()

  /// Names a saved position to upload; the position itself lives in the database.
  private struct ProgressUpload: Sendable {
    let instanceId: String
    let bookId: String
    let version: UInt64
  }

  typealias ProgressCheckpoint = [String: UInt64]

  private let logger = AppLogger(.reader)

  private var pendingUploads: [String: ProgressUpload] = [:]
  private var uploadTasks: [String: Task<Void, Never>] = [:]

  private struct CheckpointWaiter {
    let checkpoint: ProgressCheckpoint
    let continuation: CheckedContinuation<Void, Never>
  }

  private var checkpointWaiters: [CheckpointWaiter] = []

  private var progressVersionSeedByBook: [String: UInt64] = [:]
  private var latestSubmittedProgressVersionByBook: [String: UInt64] = [:]
  private var latestSettledProgressVersionByBook: [String: UInt64] = [:]

  private init() {}

  /// Returns once the page is saved on the device; the upload follows on its own.
  func submitPageProgress(instanceId: String, bookId: String, page: Int, completed: Bool) async {
    do {
      let database = try await DatabaseOperator.database()
      try await database.saveLocalPageProgress(
        instanceId: instanceId, bookId: bookId, page: page, completed: completed)
      logger.debug("💾 [Progress/Page] Saved: book=\(bookId), page=\(page), completed=\(completed)")
      guard instanceId != LocalInstance.instanceId else { return }
      enqueueUpload(instanceId: instanceId, bookId: bookId, trigger: "page")
    } catch {
      await MainActor.run { ErrorManager.shared.alert(error: error) }
    }
  }

  func submitEpubProgression(
    instanceId: String, bookId: String, globalPageNumber: Int,
    progression: R2Progression, mode: ProgressPersistenceMode
  ) async {
    do {
      let database = try await DatabaseOperator.database()
      guard
        try await database.saveLocalEpubProgression(
          instanceId: instanceId, bookId: bookId, progression: progression,
          page: globalPageNumber, mode: mode
        )
      else { return }
      guard mode == .synced else { return }
      enqueueUpload(instanceId: instanceId, bookId: bookId, trigger: "epub")
    } catch {
      await MainActor.run { ErrorManager.shared.alert(error: error) }
    }
  }

  func resumeEpubSynchronization(instanceId: String, bookId: String) async {
    do {
      let database = try await DatabaseOperator.database()
      guard try await database.releaseLocalEpubProgression(instanceId: instanceId, bookId: bookId) else { return }
      enqueueUpload(instanceId: instanceId, bookId: bookId, trigger: "resume")
    } catch {
      await MainActor.run { ErrorManager.shared.alert(error: error) }
    }
  }

  func captureProgressCheckpoint(
    bookIds: Set<String>,
    waitForRecentFlush: Bool = false,
    flushGrace: Duration = .milliseconds(180)
  ) async -> ProgressCheckpoint {
    guard !bookIds.isEmpty else { return [:] }

    var checkpoint = buildCheckpoint(bookIds: bookIds)
    guard waitForRecentFlush else {
      logger.debug(
        "📍 [Progress/Checkpoint] Captured: \(checkpointSummary(checkpoint))"
      )
      return checkpoint
    }

    guard checkpoint.isEmpty, !hasPendingDispatchWork(for: bookIds) else {
      logger.debug(
        "📍 [Progress/Checkpoint] Captured after flush gate: \(checkpointSummary(checkpoint))"
      )
      return checkpoint
    }

    let pollInterval = Duration.milliseconds(30)
    var elapsed = Duration.zero
    while elapsed < flushGrace {
      try? await Task.sleep(for: pollInterval)
      elapsed += pollInterval
      checkpoint = buildCheckpoint(bookIds: bookIds)
      if !checkpoint.isEmpty || hasPendingDispatchWork(for: bookIds) {
        logger.debug(
          "📍 [Progress/Checkpoint] Captured after grace wait: \(checkpointSummary(checkpoint))"
        )
        return checkpoint
      }
    }

    logger.debug(
      "📍 [Progress/Checkpoint] Empty after grace wait: books=\(bookIds.count)"
    )
    return checkpoint
  }

  func waitUntilCheckpointReached(
    _ checkpoint: ProgressCheckpoint,
    timeout: Duration = .seconds(6)
  ) async -> Bool {
    guard !checkpoint.isEmpty else { return true }

    logger.debug(
      "⏳ [Progress/Checkpoint] Waiting: \(checkpointSummary(checkpoint)), timeout=\(timeout)"
    )

    if isCheckpointReached(checkpoint) {
      logger.debug(
        "✅ [Progress/Checkpoint] Already reached: \(checkpointSummary(checkpoint))"
      )
      return true
    }

    return await withTaskGroup(of: Bool.self) { group in
      group.addTask {
        await self.waitForCheckpoint(checkpoint)
        return true
      }
      group.addTask {
        try? await Task.sleep(for: timeout)
        return false
      }
      let result = await group.next() ?? false
      group.cancelAll()
      if !result {
        self.removeCheckpointWaiters(for: checkpoint)
        self.logger.warning(
          "⚠️ [Progress/Checkpoint] Wait timed out: \(self.checkpointSummary(checkpoint))"
        )
      } else {
        self.logger.debug(
          "✅ [Progress/Checkpoint] Reached: \(self.checkpointSummary(checkpoint))"
        )
      }
      return result
    }
  }

  private func waitForCheckpoint(_ checkpoint: ProgressCheckpoint) async {
    if isCheckpointReached(checkpoint) {
      return
    }
    await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
      checkpointWaiters.append(
        CheckpointWaiter(checkpoint: checkpoint, continuation: continuation)
      )
    }
  }

  private func removeCheckpointWaiters(for checkpoint: ProgressCheckpoint) {
    checkpointWaiters.removeAll { waiter in
      if waiter.checkpoint == checkpoint {
        waiter.continuation.resume()
        return true
      }
      return false
    }
  }

  /// Resume waiters whose required progress versions are now settled.
  private func notifyCheckpointWaiters() {
    checkpointWaiters.removeAll { waiter in
      if isCheckpointReached(waiter.checkpoint) {
        waiter.continuation.resume()
        return true
      }
      return false
    }
  }

  private func enqueueUpload(instanceId: String, bookId: String, trigger: String) {
    let version = nextProgressVersion(for: bookId)
    pendingUploads[bookId] = ProgressUpload(instanceId: instanceId, bookId: bookId, version: version)
    startUpload(for: bookId, trigger: trigger)
  }

  private func startUpload(for bookId: String, trigger: String) {
    guard uploadTasks[bookId] == nil else {
      logger.debug(
        "⏳ [Progress/Upload] Skip dispatch: in-flight request exists, book=\(bookId), trigger=\(trigger)"
      )
      return
    }

    uploadTasks[bookId] = Task(priority: .userInitiated) { [weak self] in
      await self?.executeUpload(bookId: bookId, trigger: trigger)
    }
  }

  private func executeUpload(bookId: String, trigger: String) async {
    if let upload = pendingUploads.removeValue(forKey: bookId) {
      logger.debug(
        "📤 [Progress/Upload] Dispatching update: book=\(bookId), version=\(upload.version), trigger=\(trigger)"
      )
      await ProgressSyncService.shared.syncPendingProgress(
        instanceId: upload.instanceId, showsNotifications: false)
      markProgressSettled(bookId: bookId, version: upload.version)
    }

    uploadTasks.removeValue(forKey: bookId)
    notifyCheckpointWaiters()

    if pendingUploads[bookId] != nil {
      startUpload(for: bookId, trigger: "drain")
    }
  }

  private func hasPendingDispatchWork(for bookIds: Set<String>) -> Bool {
    for bookId in bookIds {
      if pendingUploads[bookId] != nil { return true }
      if uploadTasks[bookId] != nil { return true }
    }
    return false
  }

  private func nextProgressVersion(for bookId: String) -> UInt64 {
    let nextVersion = (progressVersionSeedByBook[bookId] ?? 0) + 1
    progressVersionSeedByBook[bookId] = nextVersion
    latestSubmittedProgressVersionByBook[bookId] = nextVersion
    return nextVersion
  }

  private func buildCheckpoint(bookIds: Set<String>) -> ProgressCheckpoint {
    var checkpoint: ProgressCheckpoint = [:]
    for bookId in bookIds {
      let version = latestSubmittedProgressVersionByBook[bookId] ?? 0
      if version > 0 {
        checkpoint[bookId] = version
      }
    }
    return checkpoint
  }

  /// A position settles when its upload attempt ends. One that failed stays queued, and
  /// server refreshes leave queued progress alone.
  private func markProgressSettled(bookId: String, version: UInt64) {
    let previousSettled = latestSettledProgressVersionByBook[bookId] ?? 0
    if version > previousSettled {
      latestSettledProgressVersionByBook[bookId] = version
    }
    logger.debug("✅ [Progress/Checkpoint] Settled version: book=\(bookId), version=\(version)")
  }

  private func isCheckpointReached(_ checkpoint: ProgressCheckpoint) -> Bool {
    checkpoint.allSatisfy { bookId, requiredVersion in
      (latestSettledProgressVersionByBook[bookId] ?? 0) >= requiredVersion
    }
  }

  private func checkpointSummary(_ checkpoint: ProgressCheckpoint) -> String {
    guard !checkpoint.isEmpty else { return "entries=0" }

    let sortedEntries = checkpoint.sorted(by: { $0.key < $1.key })
    let sample = sortedEntries.prefix(3).map { "\($0.key)=v\($0.value)" }.joined(separator: ", ")
    let suffix = checkpoint.count > 3 ? ", ..." : ""
    return "entries=\(checkpoint.count), sample=[\(sample)\(suffix)]"
  }
}
