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
        } else {
          // No-op if we were already in manual offline mode.
          AppConfig.enterAutoOfflineMode()
        }
      }
    }

    guard AppConfig.isLoggedIn else { return }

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
    /// Makes protected servers require authentication again.
    func revokeProtectedAccess() {
      LocalDeviceAuthenticationService.shared.clearProtectedAccess()
      AppConfig.showProtectedServers = false
    }

    /// True when a cold launch must leave this server instead of prompting.
    func isFallbackRequired(instanceId: String) async -> Bool {
      guard AppConfig.protectedServerLeaveBehavior != .off,
        !LocalDeviceAuthenticationService.shared.hasProtectedAccess,
        let database = await DatabaseOperator.databaseIfConfigured()
      else { return false }
      return (try? await database.isServerProtected(instanceId: instanceId)) ?? false
    }

    func switchToFallbackServer(authViewModel: AuthViewModel) async {
      // Unstructured: the switch changes the view task id, which cancels the
      // caller, and the switch must still finish.
      await Task {
        if await switchToSelectedFallback(authViewModel: authViewModel) { return }
        if await LocalInstanceService.enterLocalLibrary(authViewModel: authViewModel) { return }
        authViewModel.logout(clearCurrent: true)
      }.value
    }

    /// False when no remote fallback is selected, or switching to it failed.
    private func switchToSelectedFallback(authViewModel: AuthViewModel) async -> Bool {
      let fallbackId = AppConfig.protectedServerFallbackInstanceId
      guard !fallbackId.isEmpty,
        let database = await DatabaseOperator.databaseIfConfigured(),
        let instance = try? await database.fetchServerDisplayItem(instanceId: fallbackId),
        !instance.protected
      else { return false }
      return await authViewModel.switchTo(instance: instance)
    }
  #endif

  /// Tear down connectivity side effects on logout.
  func deactivate() {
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
    if !AppConfig.offlinePaused {
      OfflineManager.shared.triggerSync(
        instanceId: AppConfig.current.instanceId, restart: true)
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

    let reachable = await authViewModel.loadCurrentUser()

    // Re-check before mutating state: `loadCurrentUser` returns `true` on
    // `.unauthorized` after logging out, and another recovery path may have
    // already exited offline while this probe was in flight.
    guard AppConfig.isLoggedIn else { return .stop }
    if !AppConfig.isOffline {
      return reachable ? .recovered : .stop
    }
    guard AppConfig.connectionState.allowsAutomaticRecovery else { return .stop }
    guard reachable else { return .retry }

    AppConfig.exitOfflineMode()
    if AppConfig.enableSSE {
      await SSEService.shared.connect()
    }
    ErrorManager.shared.notify(
      message: String(localized: "settings.connection_restored")
    )
    // `handleCameOnline` handles pending progress and download resume once
    // the flag transitions back to online.
    return .recovered
  }
}
