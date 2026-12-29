//
// OfflineRecoveryService.swift
//
//

import Foundation

/// Drives the recovery probe loop that runs while the app is in auto-entered
/// offline mode. Periodically invokes a consumer-provided `probe` closure with
/// exponential backoff between attempts; exits when the probe reports a
/// successful recovery or a no-longer-eligible state.
///
/// Why a probe loop instead of relying on `NWPathMonitor` alone: in KMReader
/// "offline mode" means "the configured Komga server is unreachable," not
/// "the device has no network." The device's network path is frequently
/// satisfied during a server-side hiccup (NAS rebooting, reverse proxy down,
/// VPN flap, DNS dropout), so a pure `NWPathMonitor` trigger would never fire
/// and the app would stay stuck in auto-offline indefinitely. `NWPathMonitor`
/// is still useful as a wake-up signal (call `wakeNow` to skip the current
/// backoff and probe immediately) but the loop is the workhorse.
///
/// Backoff: 5s → 10s → 20s → 40s → 80s → 160s → 300s (capped at 5 minutes).
/// Capped because indefinite doubling would push retry intervals to hours,
/// well beyond a reasonable expectation of how long a server outage lasts
/// before the user notices and intervenes manually. 5 minutes is a balance
/// between not hammering the server and recovering promptly once it's back.
@MainActor
final class OfflineRecoveryService {
  enum ProbeResult {
    case recovered
    case retry
    case stop
  }

  static let shared = OfflineRecoveryService()

  /// Closure that performs one server probe attempt.
  ///
  /// The consumer is responsible for performing all post-recovery work (e.g.,
  /// calling `AppConfig.exitOfflineMode`, reconnecting SSE, notifying the
  /// user) within the probe before returning `.recovered`.
  var probe: (() async -> ProbeResult)?

  private var task: Task<Void, Never>?
  private var taskID: UUID?
  /// Instance the running loop probes; switching servers replaces it.
  private var taskInstanceId: String?
  private var sleepTask: Task<Bool, Never>?
  private var sleepID: UUID?
  private var nextBackoffSeconds: UInt64 = 5
  /// When the last probe recovered. If auto-offline re-enters soon after (for
  /// example a partially responsive server failing post-recovery traffic), keep
  /// backing off instead of restarting at the minimum interval.
  private var lastRecoveredAt: Date?
  /// Instance that recorded `lastRecoveredAt`, so a newly selected server never
  /// inherits another server's backoff.
  private var lastRecoveredInstanceId: String?
  private static let flapWindowSeconds: TimeInterval = 60
  private let logger = AppLogger(.api)

  private init() {}

  /// Begin the recovery probe loop if it is not already running. A new loop
  /// starts with the minimum backoff.
  func startIfNeeded() {
    let instanceId = AppConfig.current.instanceId
    if task != nil, taskInstanceId == instanceId { return }
    let isFlapping =
      lastRecoveredInstanceId == instanceId
      && (lastRecoveredAt.map { Date().timeIntervalSince($0) < Self.flapWindowSeconds } ?? false)
    startTask(resetBackoff: !isFlapping, instanceId: instanceId)
  }

  /// Records a successful recovery for `instanceId`. Call before publishing the
  /// online transition, which stops the loop.
  func noteRecovered(for instanceId: String) {
    lastRecoveredAt = Date()
    lastRecoveredInstanceId = instanceId
  }

  /// Wake the loop by cancelling the current sleep and probing immediately,
  /// while preserving the current backoff interval. If a probe is already in
  /// flight, this is a no-op so we do not duplicate server requests.
  func wakeNow() {
    guard task != nil, taskInstanceId == AppConfig.current.instanceId else {
      startIfNeeded()
      return
    }
    sleepTask?.cancel()
  }

  /// Cancel the recovery loop. Used when the app exits auto-offline mode by
  /// any path (probe success, manual reconnect, login, transition to manual
  /// offline mode). Safe to call when no loop is running.
  /// Keeps `nextBackoffSeconds` and `lastRecoveredAt` so a rapid re-entry backs
  /// off; `startTask(resetBackoff: true)` clears them once the flap window passes.
  func stop() {
    task?.cancel()
    sleepTask?.cancel()
    task = nil
    taskID = nil
    taskInstanceId = nil
    sleepTask = nil
    sleepID = nil
  }

  private func startTask(resetBackoff: Bool, instanceId: String) {
    task?.cancel()
    if resetBackoff {
      nextBackoffSeconds = 5
      lastRecoveredAt = nil
      lastRecoveredInstanceId = nil
    }
    let delayFirstProbe = !resetBackoff
    let id = UUID()
    taskID = id
    taskInstanceId = instanceId
    task = Task { [weak self] in
      await self?.runLoop(taskID: id, delayFirstProbe: delayFirstProbe)
    }
  }

  private func runLoop(taskID id: UUID, delayFirstProbe: Bool) async {
    logger.debug("🔁 [OfflineRecovery] Loop started")
    defer {
      logger.debug("🔁 [OfflineRecovery] Loop ended")
      if taskID == id {
        task = nil
        taskID = nil
        taskInstanceId = nil
        sleepTask = nil
        sleepID = nil
      }
    }

    var sleepBeforeProbe = delayFirstProbe
    while !Task.isCancelled {
      if sleepBeforeProbe {
        // Rapid re-entry after a recovery: wait out the backoff before probing again.
        sleepBeforeProbe = false
      } else {
        let result = await (probe?() ?? .stop)
        // A cancelled or replaced loop must not record its late result.
        guard taskID == id, !Task.isCancelled else { return }
        switch result {
        case .recovered:
          // The probe already called `noteRecovered(for:)` before going online.
          logger.info("✅ [OfflineRecovery] Probe succeeded; exiting loop")
          return
        case .stop:
          logger.debug("🔁 [OfflineRecovery] Probe no longer eligible; exiting loop")
          return
        case .retry:
          break
        }
      }

      let sleepSeconds = nextBackoffSeconds
      logger.debug(
        "⏳ [OfflineRecovery] Sleeping \(sleepSeconds)s before next probe"
      )
      let completedSleep = await sleep(seconds: sleepSeconds)
      guard taskID == id, !Task.isCancelled else { return }
      if completedSleep {
        nextBackoffSeconds = min(sleepSeconds * 2, 300)
      }
    }
  }

  private func sleep(seconds: UInt64) async -> Bool {
    let id = UUID()
    let sleeper = Task {
      do {
        try await Task.sleep(nanoseconds: seconds * 1_000_000_000)
        return true
      } catch {
        return false
      }
    }
    sleepID = id
    sleepTask = sleeper

    let completed = await sleeper.value
    if sleepID == id {
      sleepID = nil
      sleepTask = nil
    }
    return completed
  }
}
