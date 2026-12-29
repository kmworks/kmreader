//
// InstanceLifecycleCoordinator.swift
//
//

import Foundation
import SwiftUI

/// Single owner of instance activation, deactivation, and connectivity-driven
/// side effects (SSE, offline recovery, profile/komf/tracker refresh, sync).
@MainActor
final class InstanceLifecycleCoordinator {
  static let shared = InstanceLifecycleCoordinator()

  private let logger = AppLogger(.auth)
  /// When a manual reconnect last reloaded the Dashboard immediately, so the
  /// following offline → online transition does not schedule a second reload.
  private var lastManualReconnectReloadAt: Date?

  private init() {}

  /// Wire long-lived recovery callbacks. Safe to call repeatedly.
  func configure(authViewModel: AuthViewModel) {
    OfflineRecoveryService.shared.probe = { [weak self, weak authViewModel] in
      guard let authViewModel else { return .stop }
      return await self?.attemptAutoOfflineRecovery(using: authViewModel) ?? .stop
    }
    NetworkPathMonitorService.shared.onPathBecameSatisfied = {
      guard AppConfig.connectionState.allowsAutomaticRecovery else { return }
      OfflineRecoveryService.shared.wakeNow()
    }
    NetworkPathMonitorService.shared.start()
  }

  /// Runs after the active instance passes the privacy gate.
  func activate(authViewModel: AuthViewModel) async {
    configure(authViewModel: authViewModel)
    guard AppConfig.isLoggedIn else { return }
    let instanceId = AppConfig.current.instanceId
    guard !instanceId.isEmpty else { return }
    logger.debug("Activating instance \(instanceId) (local: \(AppConfig.current.isLocal))")

    await DashboardLibrarySelectionStore.loadSelection(
      for: instanceId,
      preferCachedIfUnset: true
    )
    // Read list continuation is local state: load it with the instance,
    // independent of the offline-gated, debounced network catch-up.
    await ReadListReadingService.shared.refreshSnapshot()

    if AppConfig.current.isLocal {
      do {
        _ = try await LocalInstanceService.ensureLocalInstance()
      } catch {
        logger.error("Failed to prepare local instance: \(error.diagnosticDescription)")
      }
      Task {
        await LocalLibraryReconciler.shared.reconcileIfNeeded()
      }
    } else {
      // Leaving local mode releases any held folder security scopes.
      await LocalFolderAccessManager.shared.releaseAll()
    }

    if authViewModel.bootstrapState == .requiresValidation {
      if AppConfig.current.isLocal {
        authViewModel.markSessionReady()
      } else {
        let serverReachable = await authViewModel.loadCurrentUser()
        if serverReachable {
          AppConfig.exitOfflineMode()
        } else if authViewModel.isValidatingCurrentInstance(instanceId) {
          // No-op if we were already in manual offline mode.
          AppConfig.enterAutoOfflineMode()
        }
      }
    }

    guard AppConfig.isLoggedIn else { return }

    if AppConfig.capabilities.canSync {
      // Apply offline policies that cleanup deferred while this instance was inactive,
      // even while paused, so their books are queued before the user resumes.
      await reevaluateOfflinePolicies(instanceId: instanceId)
      // Launching and switching servers never pass through the foreground
      // transition that otherwise resumes the queue.
      if !AppConfig.offlinePaused {
        OfflineManager.shared.triggerSync(instanceId: instanceId, restart: true)
      }
    }
    if AppConfig.enableSSE, AppConfig.capabilities.canSync {
      await SSEService.shared.connect()
    }
    #if os(iOS) || os(macOS)
      Task {
        await KomfIntegrationStore.shared.refresh()
        await TrackerCapabilityStore.shared.refresh()
      }
    #endif
    await ExternalContentSurfaceService.refreshWidgetsForCurrentInstance()

    if AppConfig.connectionState.allowsAutomaticRecovery {
      OfflineRecoveryService.shared.startIfNeeded()
    }
  }

  #if os(iOS)
    /// Leaves a locked protected server. With automatic leaving it tries the
    /// selected server first; a network failure there lands in that server's
    /// offline mode. Any other failure ends in the local library, and logs out
    /// only when that fails too.
    func leaveProtectedServer(authViewModel: AuthViewModel) async {
      let policy: InstanceSwitchPolicy =
        AppConfig.leavesProtectedServerAutomatically ? .automatic : .interactive

      if policy.isQuiet,
        let target = await automaticLeaveTarget(),
        await authViewModel.switchTo(instance: target, policy: policy)
      {
        return
      }
      if await LocalInstanceService.enterLocalLibrary(authViewModel: authViewModel, policy: policy) {
        return
      }
      authViewModel.logout(clearCurrent: true)
    }

    /// The selected server, if it still exists and is not protected.
    private func automaticLeaveTarget() async -> ServerDisplayItem? {
      let instanceId = AppConfig.protectedServerLeaveInstanceId
      guard !instanceId.isEmpty, instanceId != LocalInstance.instanceId,
        let database = await DatabaseOperator.databaseIfConfigured(),
        let instance = try? await database.fetchServerDisplayItem(instanceId: instanceId),
        !instance.protected
      else { return nil }
      return instance
    }
  #endif

  /// Tear down connectivity side effects on logout.
  func deactivate() {
    #if os(iOS)
      LiveActivityManager.shared.endActivity()
    #endif
    OfflineRecoveryService.shared.stop()
    OfflineRecoveryService.shared.probe = nil
    NetworkPathMonitorService.shared.onPathBecameSatisfied = nil
    LibraryScopeSelectionStore.shared.unload()
    Task {
      await SSEService.shared.disconnect(notify: false, resettingCursor: true)
      await LocalFolderAccessManager.shared.releaseAll()
    }
  }

  /// Offline → online transition.
  func handleCameOnline() async {
    // Stop any recovery loop before the first await so a network blip during
    // the sync below can start a fresh loop without being killed here.
    OfflineRecoveryService.shared.stop()
    // The rows still show what was stored on the device, unless a manual
    // reconnect just reloaded them immediately.
    let recentlyReloadedManually = lastManualReconnectReloadAt.map { Date().timeIntervalSince($0) < 5 } ?? false
    lastManualReconnectReloadAt = nil
    if !recentlyReloadedManually {
      await DashboardSectionRefreshNotifier.postAll(source: .auto, reason: "Came online")
    }
    // Re-establish SSE after recovery; without this the connection stays down
    // until the next foreground transition.
    if AppConfig.enableSSE {
      await SSEService.shared.connect()
    }
    await ProgressSyncService.shared.syncPendingProgress(
      instanceId: AppConfig.current.instanceId
    )
    // Bookmarks saved while offline go out on the same transition; the service
    // no-ops when the queue is empty.
    await EpubBookmarkSyncService.shared.replayAllPending(
      instanceId: AppConfig.current.instanceId
    )
    // Pull the converged post-push state: replayed non-completed progress is
    // not re-fetched by the push itself.
    await SyncViewModel.shared.syncReadingProgressOnly(
      force: true, showsCompletionNotice: false)
    // Reconnecting after a launch-time reset applies policies before transfers resume.
    await reevaluateOfflinePolicies(instanceId: AppConfig.current.instanceId)
    if !AppConfig.offlinePaused {
      OfflineManager.shared.triggerSync(
        instanceId: AppConfig.current.instanceId, restart: true)
    }
  }

  private func reevaluateOfflinePolicies(instanceId: String) async {
    guard AppConfig.capabilities.canSync, !instanceId.isEmpty else { return }
    do {
      try await DatabaseOperator.database().reevaluateOfflinePolicies(instanceId: instanceId)
      // Keep an already-open Tasks screen current even while downloads are paused.
      await OfflineManager.shared.refreshQueueStatus(instanceId: instanceId)
    } catch {
      logger.error("Failed to re-evaluate offline policies for \(instanceId): \(error)")
    }
  }

  /// Online → offline transition.
  func handleWentOffline() async {
    // Start/stop recovery synchronously before the actor hop so a quick
    // offline → online flip cannot leave a stale recovery loop running.
    if AppConfig.connectionState.allowsAutomaticRecovery {
      OfflineRecoveryService.shared.startIfNeeded()
    } else {
      OfflineRecoveryService.shared.stop()
    }
    // Downloads keep `.pending` for automatic resume, but readers waiting on
    // them must unblock immediately instead of waiting for connectivity.
    await OfflineManager.shared.failReadingWaitersForOffline()
  }

  func handleScenePhase(_ phase: ScenePhase) async {
    switch phase {
    case .active:
      guard AppConfig.isLoggedIn else { return }
      if let database = await DatabaseOperator.databaseIfConfigured() {
        await database.updateInstanceLastUsed(instanceId: AppConfig.current.instanceId)
      }
      if AppConfig.current.isLocal {
        Task {
          await LocalLibraryReconciler.shared.reconcileOnForeground()
        }
      }
      if AppConfig.capabilities.canSync, !AppConfig.offlinePaused {
        OfflineManager.shared.triggerSync(
          instanceId: AppConfig.current.instanceId, restart: true)
      }
      // Push any offline-queued progress first so the pull below observes the
      // converged server state.
      await ProgressSyncService.shared.syncPendingProgress(
        instanceId: AppConfig.current.instanceId
      )
      await EpubBookmarkSyncService.shared.replayAllPending(
        instanceId: AppConfig.current.instanceId
      )
      await SyncViewModel.shared.syncReadingProgressOnForeground()
      if AppConfig.enableSSE, AppConfig.capabilities.canSync {
        await SSEService.shared.connect()
      }
    case .background:
      await SSEService.shared.disconnect(notify: false)
      await ExternalContentSurfaceService.refreshWidgetsForCurrentInstance()
    default:
      break
    }
  }

  /// Manual exit from offline mode: probe the server first, and stay offline
  /// when it does not answer.
  func reconnect(using authViewModel: AuthViewModel) async -> Bool {
    guard !AppConfig.current.isLocal else { return false }
    let serverReachable = await authViewModel.loadCurrentUser()
    let reconnected = serverReachable && AppConfig.isLoggedIn
    guard reconnected else { return false }
    // Associate this transition with its manual reload before publishing it, so the
    // connectivity observer never schedules a duplicate automatic reload.
    lastManualReconnectReloadAt = Date()
    AppConfig.exitOfflineMode()
    await SSEService.shared.connect()
    ErrorManager.shared.notify(message: String(localized: "settings.connection_restored"))
    await DashboardSectionRefreshNotifier.postAll(source: .manual, reason: "Reconnected")
    return true
  }

  /// Probe the server while in auto-offline mode and exit offline on success.
  /// Returns `.recovered` iff this call transitioned offline → online.
  func attemptAutoOfflineRecovery(
    using authViewModel: AuthViewModel
  ) async -> OfflineRecoveryService.ProbeResult {
    guard AppConfig.isLoggedIn else { return .stop }
    guard AppConfig.connectionState.allowsAutomaticRecovery else { return .stop }
    // A server switch clears the instance until its target signs in; retry once
    // the switch resolves instead of probing the outgoing server without credentials.
    guard !authViewModel.isSwitching, !AppConfig.current.instanceId.isEmpty else { return .retry }

    let reachable = await authViewModel.loadCurrentUser()

    // A cancelled loop's late probe must never publish online state into a newer cycle.
    guard !Task.isCancelled else { return .stop }
    // Re-check before mutating state: `loadCurrentUser` returns `true` on
    // `.unauthorized` after logging out, and another recovery path may have
    // already exited offline while this probe was in flight.
    guard AppConfig.isLoggedIn else { return .stop }
    if !AppConfig.isOffline {
      return reachable ? .recovered : .stop
    }
    guard AppConfig.connectionState.allowsAutomaticRecovery else { return .stop }
    guard reachable else { return .retry }

    // Record the recovery before publishing the transition (which stops the loop),
    // so rapid re-entry backs off. `handleCameOnline` reconnects SSE and resumes work.
    OfflineRecoveryService.shared.noteRecovered(for: AppConfig.current.instanceId)
    AppConfig.exitOfflineMode()
    ErrorManager.shared.notify(
      message: String(localized: "settings.connection_restored")
    )
    // `handleCameOnline` handles pending progress and download resume once
    // the flag transitions back to online.
    return .recovered
  }
}
