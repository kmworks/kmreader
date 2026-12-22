//
// ContentView.swift
//
//

import SwiftUI

struct ContentView: View {
  let authViewModel: AuthViewModel
  let readerPresentation: ReaderPresentationManager
  @Environment(\.scenePhase) private var scenePhase

  @AppStorage("isLoggedInV2") private var isLoggedIn: Bool = false
  @AppStorage("currentAccount") private var current: Current = .init()
  @AppStorage("isOffline") private var isOffline: Bool = false
  @AppStorage("privacyProtection") private var privacyProtection: Bool = false
  @AppStorage("useClassicPadNavigation") private var useClassicPadNavigation: Bool = false

  @State private var showPrivacyBlur = false
  @State private var protectedAccess: ProtectedAccessController

  #if os(iOS) || os(tvOS)
    @Namespace private var zoomNamespace
  #endif

  init(authViewModel: AuthViewModel, readerPresentation: ReaderPresentationManager) {
    self.authViewModel = authViewModel
    self.readerPresentation = readerPresentation
    _protectedAccess = State(
      initialValue: ProtectedAccessController(
        authViewModel: authViewModel,
        readerPresentation: readerPresentation
      )
    )
  }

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
    protectedAccess.canRender(instanceId: current.instanceId)
      && (authViewModel.bootstrapState == .ready || isOffline)
      && !syncViewModel.isSyncing
  }

  /// Nil while a switch signs in to its target: there is no server to open offline yet.
  private var enterOfflineMode: (() -> Void)? {
    guard !authViewModel.isSwitching else { return nil }
    return { AppConfig.enterAutoOfflineMode() }
  }

  private var protectedAccessInstanceId: String? {
    isLoggedIn ? current.instanceId : nil
  }

  private var automaticReadingHistorySyncTrigger: String {
    guard isLoggedIn, authViewModel.bootstrapState == .ready, !isOffline, !current.instanceId.isEmpty
    else {
      return ""
    }
    return current.instanceId
  }

  var body: some View {
    // Not a `Group`: it would apply the overlays below to each branch anew, and
    // replacing the content would dismiss an alert that is on screen.
    ZStack {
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
            SplashView(syncViewModel: syncViewModel, enterOfflineMode: enterOfflineMode)
          }
        }
        .task(id: automaticReadingHistorySyncTrigger) {
          guard !automaticReadingHistorySyncTrigger.isEmpty else { return }
          await ProgressSyncService.shared.syncPendingProgress(
            instanceId: automaticReadingHistorySyncTrigger)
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
            // Swaps content for the splash synchronously when reauthentication is due.
            protectedAccess.sceneDidBecomeActive()
            withAnimation(.appCurve(0.2)) {
              showPrivacyBlur = false
            }

            // Wake the recovery loop if we're in auto-offline before any
            // privacy re-authentication completes.
            if AppConfig.connectionState.allowsAutomaticRecovery {
              OfflineRecoveryService.shared.wakeNow()
            }
          } else if phase == .inactive {
            protectedAccess.sceneWillResignActive()
            // Lift the mask as soon as the app starts coming forward so the
            // snapshot cross-fade reveals live content. Skip when
            // reauthentication is due — content is only swapped for the
            // splash at .active.
            if oldPhase == .background && !protectedAccess.requiresReauthentication {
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
              protectedAccess.sceneDidEnterBackground()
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
        if isLoggedIn {
          ReaderOverlay(
            namespace: zoomNamespace,
            readerPresentation: readerPresentation,
            masksContent: showPrivacyBlur || !protectedAccess.canRender(instanceId: current.instanceId)
          )
        }
      }
    #endif
    .onChange(of: protectedAccessInstanceId, initial: true) { _, instanceId in
      protectedAccess.instanceDidChange(to: instanceId)
    }
    #if os(iOS)
      .background {
        ProtectedCoverPresenter(
          controller: protectedAccess,
          isPresented: isLoggedIn
            && (protectedAccess.isCoverPresented
              || (scenePhase != .active && protectedAccess.masksAppSwitcherSnapshot))
        )
      }
    #endif
    #if os(iOS) || os(tvOS)
      .overlay(alignment: .bottom) {
        NotificationOverlay()
      }
    #endif
    .overlay {
      if showPrivacyBlur {
        PrivacyMask()
      }
    }
  }
}
