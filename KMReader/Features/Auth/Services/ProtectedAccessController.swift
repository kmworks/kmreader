//
// ProtectedAccessController.swift
//

import Foundation
import SwiftUI

/// Single owner of the protected-server access gate. It decides whether the
/// current instance may render, runs device authentication, and on iOS locks
/// protected servers when the app is backgrounded and leaves them for the
/// local library. Work runs in tasks owned here, so view updates never cancel it.
@MainActor
@Observable
final class ProtectedAccessController {
  private(set) var gate: ProtectedAccessGate = .checking
  private(set) var isAuthenticating = false

  @ObservationIgnored private let authViewModel: AuthViewModel
  @ObservationIgnored private let readerPresentation: ReaderPresentationManager
  @ObservationIgnored private var evaluation: Task<Void, Never>?
  @ObservationIgnored private var evaluatingInstanceId: String?
  @ObservationIgnored private var isSceneActive = true

  init(authViewModel: AuthViewModel, readerPresentation: ReaderPresentationManager) {
    self.authViewModel = authViewModel
    self.readerPresentation = readerPresentation
  }

  func canRender(instanceId: String) -> Bool {
    switch gate {
    case .unlocked(let unlockedId, _), .locked(let unlockedId, _):
      return unlockedId == instanceId
    case .checking, .switching:
      return false
    }
  }

  /// True when the current protected server's authentication has expired.
  var requiresReauthentication: Bool {
    guard case .unlocked(let instanceId, true) = gate else { return false }
    return instanceId == AppConfig.current.instanceId
      && !LocalDeviceAuthenticationService.shared.hasProtectedAccess
  }

  /// Called with the logged-in instance id whenever it changes, including on
  /// cold launch, and with nil when logged out.
  func instanceDidChange(to instanceId: String?) {
    // The switch evaluates its target itself once the instance id is stable.
    guard gate != .switching else { return }
    guard let instanceId else {
      cancelEvaluation()
      gate = .checking
      return
    }
    guard !canRender(instanceId: instanceId), evaluatingInstanceId != instanceId else { return }

    cancelEvaluation()
    gate = .checking
    evaluatingInstanceId = instanceId
    evaluation = Task {
      guard await unlock(instanceId: instanceId, allowsLeaving: true) else { return }
      await InstanceLifecycleCoordinator.shared.activate(authViewModel: authViewModel)
    }
  }

  func sceneDidBecomeActive() {
    isSceneActive = true

    #if os(iOS)
      if case .locked(let instanceId, let promptsOnReturn) = gate {
        // Prompt once: the system authentication UI itself reactivates the scene.
        if promptsOnReturn {
          gate = .locked(instanceId: instanceId, promptsOnReturn: false)
          unlockLockedServer()
        }
        return
      }

      // An evaluation cancelled by backgrounding starts over like a cold launch.
      if gate == .checking, evaluatingInstanceId == nil, AppConfig.isLoggedIn {
        instanceDidChange(to: AppConfig.current.instanceId)
        return
      }
    #endif

    guard case .unlocked(let instanceId, _) = gate, instanceId == AppConfig.current.instanceId
    else { return }

    if requiresReauthentication {
      cancelEvaluation()
      gate = .checking
      evaluatingInstanceId = instanceId
      evaluation = Task {
        guard await unlock(instanceId: instanceId, allowsLeaving: false) else { return }
        await resumeForegroundIfActive()
      }
    } else {
      Task {
        await InstanceLifecycleCoordinator.shared.handleScenePhase(.active)
      }
    }
  }

  func sceneWillResignActive() {
    isSceneActive = false
  }

  /// Runs foreground side effects after an unlock. The system authentication
  /// UI deactivates the scene, so when it is still inactive the next
  /// `sceneDidBecomeActive` runs them instead, exactly once.
  private func resumeForegroundIfActive() async {
    guard isSceneActive else { return }
    await InstanceLifecycleCoordinator.shared.handleScenePhase(.active)
  }

  private func cancelEvaluation() {
    evaluation?.cancel()
    evaluation = nil
    evaluatingInstanceId = nil
  }

  /// Resolves the gate for `instanceId`. Returns true once it is unlocked.
  private func unlock(instanceId: String, allowsLeaving: Bool) async -> Bool {
    defer {
      if evaluatingInstanceId == instanceId {
        evaluatingInstanceId = nil
      }
    }

    guard !instanceId.isEmpty else {
      gate = .unlocked(instanceId: instanceId, protected: false)
      return true
    }

    let protected: Bool
    do {
      let database = try await DatabaseOperator.database()
      protected = try await database.isServerProtected(instanceId: instanceId)
    } catch {
      ErrorManager.shared.alert(error: error)
      authViewModel.logout(clearCurrent: true)
      return false
    }
    guard isCurrent(instanceId) else { return false }

    // The gate reads protection from the database on every activation, so it
    // keeps the synchronous copy in `Current` in sync, including for installs
    // whose stored `Current` predates the flag.
    if AppConfig.current.protected != protected {
      var current = AppConfig.current
      current.protected = protected
      AppConfig.current = current
    }

    if protected {
      #if os(iOS)
        // A cold launch leaves the protected server instead of prompting for it.
        if allowsLeaving, AppConfig.lockProtectedServersInBackground,
          !LocalDeviceAuthenticationService.shared.hasProtectedAccess
        {
          await performLeave()
          return false
        }
      #endif

      let authenticated = await authenticate()
      guard isCurrent(instanceId) else { return false }
      guard authenticated else {
        authViewModel.logout(clearCurrent: true)
        return false
      }
    }

    gate = .unlocked(instanceId: instanceId, protected: protected)
    return true
  }

  private func isCurrent(_ instanceId: String) -> Bool {
    !Task.isCancelled && AppConfig.isLoggedIn && AppConfig.current.instanceId == instanceId
  }

  private func authenticate() async -> Bool {
    isAuthenticating = true
    defer { isAuthenticating = false }
    return await LocalDeviceAuthenticationService.shared.authenticateProtectedAccess(
      reason: String(localized: "Authenticate to unlock this protected server.")
    )
  }

  #if os(iOS)
    var isCoverPresented: Bool {
      switch gate {
      case .locked, .switching:
        return true
      case .checking, .unlocked:
        return false
      }
    }

    var coverShowsProgress: Bool {
      gate == .switching
    }

    /// True when the app switcher snapshot must not show the current server.
    var masksAppSwitcherSnapshot: Bool {
      guard AppConfig.lockProtectedServersInBackground, case .unlocked(_, true) = gate else {
        return false
      }
      return true
    }

    func sceneDidEnterBackground() {
      guard AppConfig.lockProtectedServersInBackground else { return }

      LocalDeviceAuthenticationService.shared.clearProtectedAccess()
      AppConfig.showProtectedServers = false

      switch gate {
      case .unlocked(let instanceId, true), .locked(let instanceId, _):
        // The reader stays open: readers save their own progress on backgrounding.
        gate = .locked(instanceId: instanceId, promptsOnReturn: true)
      case .checking:
        // An authentication prompt cannot finish in the background, and
        // failing it would log out; re-evaluate on return instead.
        cancelEvaluation()
      case .unlocked, .switching:
        break
      }
    }

    func unlockLockedServer() {
      guard case .locked(let instanceId, _) = gate, !isAuthenticating else { return }
      Task {
        guard await authenticate(),
          case .locked(let lockedId, _) = gate,
          lockedId == instanceId,
          AppConfig.current.instanceId == instanceId
        else { return }
        gate = .unlocked(instanceId: instanceId, protected: true)
        await resumeForegroundIfActive()
      }
    }

    func leaveLockedServer() {
      guard case .locked = gate, !isAuthenticating else { return }
      cancelEvaluation()
      evaluation = Task {
        await performLeave()
      }
    }

    private func performLeave() async {
      gate = .switching
      // Readers already saved progress when backgrounded, and syncing visited
      // items here would race the switch.
      readerPresentation.closeReader(syncVisited: false)
      await InstanceLifecycleCoordinator.shared.leaveProtectedServer(authViewModel: authViewModel)
      gate = .checking

      guard AppConfig.isLoggedIn else { return }
      let instanceId = AppConfig.current.instanceId
      evaluatingInstanceId = instanceId
      guard await unlock(instanceId: instanceId, allowsLeaving: false) else { return }
      await InstanceLifecycleCoordinator.shared.activate(authViewModel: authViewModel)
    }
  #endif
}
