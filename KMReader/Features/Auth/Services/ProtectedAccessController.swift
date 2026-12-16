//
// ProtectedAccessController.swift
//

import Foundation
import SwiftUI

/// Single owner of the protected-server access gate. It decides whether the
/// current instance may render, runs device authentication, and on iOS locks
/// protected servers when the app is backgrounded and switches to the fallback
/// server. Work runs in tasks owned here, so view updates never cancel it.
@MainActor
@Observable
final class ProtectedAccessController {
  private(set) var gate: ProtectedAccessGate = .checking
  private(set) var isAuthenticating = false

  @ObservationIgnored private let authViewModel: AuthViewModel
  @ObservationIgnored private let readerPresentation: ReaderPresentationManager
  @ObservationIgnored private var evaluation: Task<Void, Never>?
  @ObservationIgnored private var evaluatingInstanceId: String?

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
      guard await unlock(instanceId: instanceId, allowsFallback: true) else { return }
      await InstanceLifecycleCoordinator.shared.activate(authViewModel: authViewModel)
    }
  }

  func sceneDidBecomeActive() {
    #if os(iOS)
      if case .locked(let instanceId, let resumption) = gate {
        switch resumption {
        case .prompt:
          // Prompt once: the system authentication UI itself reactivates the scene.
          gate = .locked(instanceId: instanceId, resumption: .manual)
          unlockLockedServer()
        case .switchServer:
          switchToFallbackServer()
        case .manual:
          break
        }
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
        guard await unlock(instanceId: instanceId, allowsFallback: false) else { return }
        await InstanceLifecycleCoordinator.shared.handleScenePhase(.active)
      }
    } else {
      Task {
        await InstanceLifecycleCoordinator.shared.handleScenePhase(.active)
      }
    }
  }

  private func cancelEvaluation() {
    evaluation?.cancel()
    evaluation = nil
    evaluatingInstanceId = nil
  }

  /// Resolves the gate for `instanceId`. Returns true once it is unlocked.
  private func unlock(instanceId: String, allowsFallback: Bool) async -> Bool {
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

    if protected {
      #if os(iOS)
        // A cold launch leaves the protected server instead of prompting for it.
        if allowsFallback, AppConfig.protectedServerLeaveBehavior != .off,
          !LocalDeviceAuthenticationService.shared.hasProtectedAccess
        {
          await performFallbackSwitch()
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

    /// The cover shows progress instead of actions while a switch is due or running.
    var coverShowsProgress: Bool {
      switch gate {
      case .locked(_, .switchServer), .switching:
        return true
      case .locked, .checking, .unlocked:
        return false
      }
    }

    /// True when the app switcher snapshot must not show the current server.
    var masksAppSwitcherSnapshot: Bool {
      guard AppConfig.protectedServerLeaveBehavior != .off,
        case .unlocked(_, true) = gate
      else { return false }
      return true
    }

    func sceneDidEnterBackground() {
      let behavior = AppConfig.protectedServerLeaveBehavior
      guard behavior != .off else { return }

      LocalDeviceAuthenticationService.shared.clearProtectedAccess()
      AppConfig.showProtectedServers = false

      switch gate {
      case .unlocked(let instanceId, true), .locked(let instanceId, _):
        // The reader stays open: readers save their own progress on backgrounding.
        gate = .locked(
          instanceId: instanceId,
          resumption: behavior == .switchServer ? .switchServer : .prompt
        )
      case .unlocked, .checking, .switching:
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
        await InstanceLifecycleCoordinator.shared.handleScenePhase(.active)
      }
    }

    func switchToFallbackServer() {
      guard gate != .switching, !isAuthenticating else { return }
      cancelEvaluation()
      evaluation = Task {
        await performFallbackSwitch()
      }
    }

    private func performFallbackSwitch() async {
      gate = .switching
      // Readers already saved progress when backgrounded, and syncing visited
      // items here would race the switch.
      readerPresentation.closeReader(syncVisited: false)
      await InstanceLifecycleCoordinator.shared.switchToFallbackServer(authViewModel: authViewModel)
      gate = .checking

      guard AppConfig.isLoggedIn else { return }
      let instanceId = AppConfig.current.instanceId
      evaluatingInstanceId = instanceId
      guard await unlock(instanceId: instanceId, allowsFallback: false) else { return }
      await InstanceLifecycleCoordinator.shared.activate(authViewModel: authViewModel)
    }
  #endif
}
