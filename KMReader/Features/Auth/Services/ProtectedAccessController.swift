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
  private var gate: ProtectedAccessGate = .checking(instanceId: nil)

  @ObservationIgnored private let authViewModel: AuthViewModel
  @ObservationIgnored private let readerPresentation: ReaderPresentationManager
  @ObservationIgnored private var evaluation: Task<Void, Never>?
  @ObservationIgnored private var isSceneActive = true

  init(authViewModel: AuthViewModel, readerPresentation: ReaderPresentationManager) {
    self.authViewModel = authViewModel
    self.readerPresentation = readerPresentation
  }

  func canRender(instanceId: String) -> Bool {
    switch gate {
    case .unlocked(let unlockedId), .locked(let unlockedId, _), .unlocking(let unlockedId):
      return unlockedId == instanceId
    case .checking, .switching:
      return false
    }
  }

  // Protection can change in the server editor without changing the instance ID.
  private var isProtectedServerUnlocked: Bool {
    let current = AppConfig.current
    return current.protected && gate == .unlocked(instanceId: current.instanceId)
  }

  /// True when the current protected server's authentication has expired.
  var requiresReauthentication: Bool {
    isProtectedServerUnlocked && !LocalDeviceAuthenticationService.shared.hasProtectedAccess
  }

  /// Called with the logged-in instance id whenever it changes, including on
  /// cold launch, and with nil when logged out.
  func instanceDidChange(to instanceId: String?) {
    // The switch evaluates its target itself once the instance id is stable.
    guard gate != .switching else { return }
    // A manual switch clears the instance id until its target signs in. Keep
    // the outgoing gate and reader meanwhile: an empty id cannot render, and a
    // refused switch returns to the still-unlocked server without re-authenticating.
    if let instanceId, instanceId.isEmpty { return }
    #if os(iOS)
      if let session = readerPresentation.currentSession, session.instanceId != instanceId {
        readerPresentation.closeReader(syncVisited: false)
      }
    #endif
    guard let instanceId else {
      cancelEvaluation()
      gate = .checking(instanceId: nil)
      return
    }
    guard !canRender(instanceId: instanceId), gate != .checking(instanceId: instanceId) else { return }

    cancelEvaluation()
    gate = .checking(instanceId: instanceId)
    evaluation = Task {
      guard await unlock(instanceId: instanceId, allowsLeaving: true) else { return }
      await InstanceLifecycleCoordinator.shared.activate(authViewModel: authViewModel)
    }
  }

  func sceneDidBecomeActive() {
    isSceneActive = true

    #if os(iOS)
      if case .locked(_, let promptsOnReturn) = gate {
        if AppConfig.leavesProtectedServerAutomatically {
          leaveLockedServer()
        } else if promptsOnReturn {
          // Prompt once: the system authentication UI itself reactivates the scene.
          unlockLockedServer()
        }
        return
      }

      // An evaluation cancelled by backgrounding starts over like a cold launch.
      if gate == .checking(instanceId: nil), AppConfig.isLoggedIn {
        instanceDidChange(to: AppConfig.current.instanceId)
        return
      }
    #endif

    guard case .unlocked(let instanceId) = gate, instanceId == AppConfig.current.instanceId
    else { return }

    if requiresReauthentication {
      cancelEvaluation()
      gate = .checking(instanceId: instanceId)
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
  }

  /// Resolves the gate for `instanceId`. Returns true once it is unlocked.
  private func unlock(instanceId: String, allowsLeaving: Bool) async -> Bool {
    // A running switch has no instance until its target has signed in.
    guard isCurrent(instanceId), !instanceId.isEmpty else { return false }

    let protected: Bool
    do {
      let database = try await DatabaseOperator.database()
      protected = try await database.isServerProtected(instanceId: instanceId)
    } catch {
      guard isCurrent(instanceId) else { return false }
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
          beginLeave()
          return false
        }
      #endif

      let authenticated = await LocalDeviceAuthenticationService.shared.authenticateProtectedAccess(
        reason: String(localized: "Authenticate to unlock this protected server.")
      )
      guard isCurrent(instanceId) else { return false }
      guard authenticated else {
        authViewModel.logout(clearCurrent: true)
        return false
      }
    }

    gate = .unlocked(instanceId: instanceId)
    return true
  }

  private func isCurrent(_ instanceId: String) -> Bool {
    !Task.isCancelled && AppConfig.isLoggedIn && AppConfig.current.instanceId == instanceId
  }

  #if os(iOS)
    private var authenticationNoticeID: UUID?

    var authenticationNotice: AppNotification? {
      guard let authenticationNoticeID else { return nil }
      return ErrorManager.shared.notifications.first { $0.id == authenticationNoticeID }
    }

    var isAuthenticating: Bool {
      if case .unlocking = gate { return true }
      return false
    }

    var isCoverPresented: Bool {
      switch gate {
      case .locked, .unlocking, .switching:
        return true
      case .checking, .unlocked:
        return false
      }
    }

    var coverShowsProgress: Bool {
      switch gate {
      case .switching:
        return true
      case .locked(_, let promptsOnReturn):
        // Returning will switch at once, so the cover never offers buttons.
        return promptsOnReturn && AppConfig.leavesProtectedServerAutomatically
      case .checking, .unlocked, .unlocking:
        return false
      }
    }

    /// True when the app switcher snapshot must not show the current server.
    var masksAppSwitcherSnapshot: Bool {
      AppConfig.lockProtectedServersInBackground && isProtectedServerUnlocked
    }

    func sceneDidEnterBackground() {
      isSceneActive = false
      guard AppConfig.lockProtectedServersInBackground else { return }

      LocalDeviceAuthenticationService.shared.clearProtectedAccess()
      AppConfig.showProtectedServers = false
      authenticationNoticeID = nil

      switch gate {
      case .unlocked(let instanceId) where isProtectedServerUnlocked:
        // The reader stays open: readers save their own progress on backgrounding.
        gate = .locked(instanceId: instanceId, promptsOnReturn: true)
      case .unlocked(let instanceId) where instanceId != AppConfig.current.instanceId:
        // Backgrounded during a manual switch: evaluate whichever server it resolves to on return.
        gate = .checking(instanceId: nil)
      case .locked(let instanceId, _), .unlocking(let instanceId):
        cancelEvaluation()
        gate = .locked(instanceId: instanceId, promptsOnReturn: true)
      case .checking:
        cancelEvaluation()
        gate = .checking(instanceId: nil)
      case .unlocked, .switching:
        break
      }
    }

    func unlockLockedServer() {
      guard case .locked(let instanceId, _) = gate else { return }
      gate = .unlocking(instanceId: instanceId)
      authenticationNoticeID = nil
      evaluation = Task {
        let authenticated = await LocalDeviceAuthenticationService.shared.authenticateProtectedAccess(
          reason: String(localized: "Authenticate to unlock this protected server.")
        ) { message in
          self.authenticationNoticeID = ErrorManager.shared.notify(message: message)
        }
        guard isCurrent(instanceId), gate == .unlocking(instanceId: instanceId) else { return }
        guard authenticated else {
          gate = .locked(instanceId: instanceId, promptsOnReturn: false)
          return
        }
        gate = .unlocked(instanceId: instanceId)
        await resumeForegroundIfActive()
      }
    }

    func leaveLockedServer() {
      guard case .locked = gate else { return }
      beginLeave()
    }

    private func beginLeave() {
      gate = .switching
      // Readers already saved progress when backgrounded, and syncing visited
      // items here would race the switch.
      readerPresentation.closeReader(syncVisited: false)
      evaluation = Task {
        await InstanceLifecycleCoordinator.shared.leaveProtectedServer(authViewModel: authViewModel)
        gate = .checking(instanceId: nil)
        evaluation = nil
        if AppConfig.isLoggedIn {
          instanceDidChange(to: AppConfig.current.instanceId)
        }
      }
    }
  #endif
}
