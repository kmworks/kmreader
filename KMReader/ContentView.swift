//
// ContentView.swift
//
//

import SwiftUI

struct ContentView: View {
  private enum ProtectedAccessGate: Equatable {
    case checking
    case locked(instanceId: String, promptPending: Bool)
    case switching
    case unlocked(instanceId: String, protected: Bool)
  }

  let authViewModel: AuthViewModel
  let readerPresentation: ReaderPresentationManager
  @Environment(\.scenePhase) private var scenePhase

  @AppStorage("isLoggedInV2") private var isLoggedIn: Bool = false
  @AppStorage("currentAccount") private var current: Current = .init()
  @AppStorage("isOffline") private var isOffline: Bool = false
  @AppStorage("privacyProtection") private var privacyProtection: Bool = false
  @AppStorage("useClassicPadNavigation") private var useClassicPadNavigation: Bool = false

  @State private var showPrivacyBlur = false
  @State private var protectedAccessGate: ProtectedAccessGate = .checking

  #if os(iOS)
    @State private var coverModel = ProtectedCoverModel()
  #endif

  #if os(iOS) || os(tvOS)
    @Namespace private var zoomNamespace
  #endif

  private var syncViewModel: SyncViewModel {
    SyncViewModel.shared
  }

  private var context: AppViewContext {
    AppViewContext(
      authViewModel: authViewModel,
      readerPresentation: readerPresentation
    )
  }

  private var isReady: Bool {
    hasRenderableAccessForCurrentInstance
      && (authViewModel.bootstrapState == .ready || isOffline)
      && !syncViewModel.isSyncing
  }

  private var hasRenderableAccessForCurrentInstance: Bool {
    switch protectedAccessGate {
    case .unlocked(let instanceId, _), .locked(let instanceId, _):
      // A locked server stays mounted underneath the cover.
      return instanceId == current.instanceId
    case .checking, .switching:
      return false
    }
  }

  private var shouldReauthenticateProtectedCurrentInstance: Bool {
    guard case .unlocked(let instanceId, let protected) = protectedAccessGate else {
      return false
    }
    return instanceId == current.instanceId
      && protected
      && !LocalDeviceAuthenticationService.shared.hasProtectedAccess
  }

  private var protectedAccessTaskID: String {
    guard isLoggedIn else { return "logged-out" }
    // Restarts the view task once the switch is over.
    guard protectedAccessGate != .switching else { return "switching" }
    return current.instanceId
  }

  private var automaticReadingHistorySyncTrigger: String {
    guard isLoggedIn, authViewModel.bootstrapState == .ready, !isOffline, !current.instanceId.isEmpty
    else {
      return ""
    }
    return current.instanceId
  }

  var body: some View {
    Group {
      if isLoggedIn {
        Group {
          if isReady {
            #if os(macOS)
              MainSplitView(context: context)
            #elseif os(iOS)
              if PlatformHelper.isPad {
                if #available(iOS 18.0, *), !useClassicPadNavigation {
                  PadTabView(context: context)
                } else {
                  MainSplitView(context: context)
                }
              } else {
                if #available(iOS 18.0, *) {
                  PhoneTabView(context: context)
                } else {
                  OldTabView(context: context)
                }
              }
            #elseif os(tvOS)
              if #available(tvOS 18.0, *) {
                TVTabView(context: context)
              } else {
                OldTabView(context: context)
              }
            #endif
          } else {
            SplashView(syncViewModel: syncViewModel) {
              AppConfig.enterAutoOfflineMode()
            }
          }
        }
        .task(id: protectedAccessTaskID) {
          guard isLoggedIn else { return }
          guard await unlockProtectedCurrentInstanceForRendering() else { return }
          await InstanceLifecycleCoordinator.shared.activate(authViewModel: authViewModel)
        }
        .task(id: automaticReadingHistorySyncTrigger) {
          guard !automaticReadingHistorySyncTrigger.isEmpty else { return }
          await syncViewModel.syncReadingProgressOnForeground()
        }
        .onChange(of: isOffline) { oldValue, newValue in
          if oldValue && !newValue {
            Task {
              await InstanceLifecycleCoordinator.shared.handleCameOnline()
            }
          }
          if !oldValue && newValue {
            Task {
              await InstanceLifecycleCoordinator.shared.handleWentOffline()
            }
          }
        }
        .onChange(of: scenePhase) { oldPhase, phase in
          if phase == .active {
            #if os(iOS)
              resumeLockedInstance()
            #endif
            let shouldReauthenticate = shouldReauthenticateProtectedCurrentInstance
            if shouldReauthenticate {
              protectedAccessGate = .checking
            }

            withAnimation(.appCurve(0.2)) {
              showPrivacyBlur = false
            }

            // Wake the recovery loop if we're in auto-offline before any
            // privacy re-authentication completes.
            if AppConfig.connectionState.allowsAutomaticRecovery {
              OfflineRecoveryService.shared.wakeNow()
            }
            Task {
              if shouldReauthenticate {
                guard await unlockProtectedCurrentInstanceForRendering(allowsFallback: false)
                else { return }
              } else {
                // A locked or switching server resumes its own side effects.
                guard case .unlocked = protectedAccessGate, hasRenderableAccessForCurrentInstance
                else { return }
              }
              await InstanceLifecycleCoordinator.shared.handleScenePhase(.active)
            }
          } else if phase == .inactive {
            #if os(iOS)
              // Mask before the app switcher snapshot, which can precede .background.
              if AppConfig.protectedServerLeaveBehavior != .off,
                case .unlocked(_, let protected) = protectedAccessGate,
                protected
              {
                showPrivacyBlur = true
              }
            #endif
            // Lift the mask as soon as the app starts coming forward so the
            // snapshot cross-fade reveals live content. Skip when
            // reauthentication is due — content is only swapped for the
            // splash at .active.
            if oldPhase == .background && !shouldReauthenticateProtectedCurrentInstance {
              withAnimation(.appCurve(0.2)) {
                showPrivacyBlur = false
              }
            }
          } else if phase == .background {
            // The general privacy mask applies only on real backgrounding, so the
            // swipe-to-switcher gesture keeps showing live content. No
            // fade-in here: the switcher snapshot is taken while the
            // animation is still running and would capture the mask
            // mid-fade, leaving content visible in the card.
            if privacyProtection {
              showPrivacyBlur = true
            }
            #if os(iOS)
              if AppConfig.protectedServerLeaveBehavior != .off {
                lockForBackgrounding()
              }
            #endif
            Task(priority: .utility) {
              await InstanceLifecycleCoordinator.shared.handleScenePhase(.background)
            }
          }
        }
      } else {
        LandingView(authViewModel: authViewModel)
          .onAppear {
            InstanceLifecycleCoordinator.shared.deactivate()
          }
      }
    }
    #if os(iOS) || os(tvOS)
      .environment(\.zoomNamespace, zoomNamespace)
      .overlay {
        ReaderOverlay(
          namespace: zoomNamespace,
          readerPresentation: readerPresentation,
          masksContent: showPrivacyBlur
        )
      }
    #endif
    #if os(iOS)
      .background {
        ProtectedCoverPresenter(model: coverModel, isPresented: isCoverPresented)
      }
      .onChange(of: coverModel.requestedAction) { _, action in
        guard let action else { return }
        coverModel.requestedAction = nil
        Task {
          switch action {
          case .unlock:
            await unlockLockedInstance()
          case .switchServer:
            await switchToFallbackServer()
          }
        }
      }
    #endif
    #if os(iOS) || os(tvOS)
      .overlay(alignment: .bottom) {
        NotificationOverlay()
      }
    #endif
    .overlay {
      if showPrivacyBlur {
        Rectangle()
          .fill(.ultraThinMaterial)
          .ignoresSafeArea()
      }
    }
  }

  #if os(iOS)
    private var isCoverPresented: Bool {
      guard isLoggedIn else { return false }
      switch protectedAccessGate {
      case .locked, .switching:
        return true
      case .checking, .unlocked:
        return false
      }
    }

    private func lockForBackgrounding() {
      InstanceLifecycleCoordinator.shared.revokeProtectedAccess()

      switch protectedAccessGate {
      case .unlocked(let instanceId, true), .locked(let instanceId, _):
        coverModel.showsProgress = AppConfig.protectedServerLeaveBehavior == .switchServer
        protectedAccessGate = .locked(instanceId: instanceId, promptPending: true)
      default:
        break
      }
    }

    private func resumeLockedInstance() {
      guard case .locked(let instanceId, let promptPending) = protectedAccessGate else { return }

      if AppConfig.protectedServerLeaveBehavior == .switchServer {
        Task { await switchToFallbackServer() }
      } else if promptPending {
        // Cleared first: the authentication prompt triggers .active again.
        protectedAccessGate = .locked(instanceId: instanceId, promptPending: false)
        Task { await unlockLockedInstance() }
      }
    }

    private func unlockLockedInstance() async {
      let authenticated = await LocalDeviceAuthenticationService.shared.authenticateProtectedAccess(
        reason: String(localized: "Authenticate to unlock this protected server.")
      )
      guard authenticated,
        case .locked(let instanceId, _) = protectedAccessGate,
        instanceId == current.instanceId
      else { return }

      protectedAccessGate = .unlocked(instanceId: instanceId, protected: true)
      await InstanceLifecycleCoordinator.shared.handleScenePhase(.active)
    }

    private func switchToFallbackServer() async {
      guard protectedAccessGate != .switching else { return }
      coverModel.showsProgress = true
      protectedAccessGate = .switching
      // Readers already saved progress when they were backgrounded, and syncing
      // visited items here would race the switch.
      readerPresentation.closeReader(syncVisited: false)
      await InstanceLifecycleCoordinator.shared.switchToFallbackServer(authViewModel: authViewModel)
      // The new instance id restarts the view task, which unlocks it.
      protectedAccessGate = .checking
    }
  #endif

  private func unlockProtectedCurrentInstanceForRendering(
    allowsFallback: Bool = true
  ) async -> Bool {
    guard isLoggedIn else {
      protectedAccessGate = .checking
      return false
    }

    // A switch clears the instance id midway; nothing may render until it ends.
    guard protectedAccessGate != .switching else { return false }

    let instanceId = current.instanceId
    // A locked server is unlocked from its cover.
    if case .locked(let lockedId, _) = protectedAccessGate, lockedId == instanceId {
      return false
    }
    protectedAccessGate = .checking

    guard !instanceId.isEmpty else {
      protectedAccessGate = .unlocked(instanceId: instanceId, protected: false)
      return true
    }

    #if os(iOS)
      if allowsFallback,
        await InstanceLifecycleCoordinator.shared.isFallbackRequired(instanceId: instanceId)
      {
        guard protectedAccessGate == .checking, current.instanceId == instanceId else {
          return false
        }
        await switchToFallbackServer()
        return false
      }
    #endif

    let result = await authenticateProtectedCurrentInstanceIfNeeded(instanceId: instanceId)
    guard result.authenticated else { return false }
    guard isLoggedIn, current.instanceId == instanceId else { return false }

    protectedAccessGate = .unlocked(instanceId: instanceId, protected: result.protected)
    return true
  }

  private func authenticateProtectedCurrentInstanceIfNeeded(
    instanceId: String
  ) async -> (authenticated: Bool, protected: Bool) {
    guard isLoggedIn, !instanceId.isEmpty else { return (true, false) }

    do {
      let database = try await DatabaseOperator.database()
      let protected = try await database.isServerProtected(instanceId: instanceId)
      guard protected else { return (true, false) }

      let authenticated = await LocalDeviceAuthenticationService.shared.authenticateProtectedAccess(
        reason: String(localized: "Authenticate to unlock this protected server.")
      )
      guard authenticated else {
        authViewModel.logout(clearCurrent: true)
        return (false, true)
      }

      return (true, true)
    } catch {
      ErrorManager.shared.alert(error: error)
      authViewModel.logout(clearCurrent: true)
      return (false, true)
    }
  }
}
