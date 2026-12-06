//
// ExternalImportPromptHost.swift
//
//

import SwiftUI

/// Hosts the Open-In confirmation alert per main window. Only an active
/// window holding the coordinator's claim presents the alert; backgrounding
/// or closing that window hands the unanswered prompt to another window.
/// On iOS the alert is presented from the window's top-most controller so it
/// appears above the reader's full-screen cover and sheets.
struct ExternalImportPromptHost<Content: View>: View {
  @Environment(\.scenePhase) private var scenePhase
  private let content: Content
  @State private var coordinator = LocalExternalImportCoordinator.shared
  @State private var windowId = UUID()
  @State private var isPresented = false

  init(@ViewBuilder content: () -> Content) {
    self.content = content()
  }

  var body: some View {
    #if os(iOS)
      content
        .background {
          TopmostAlertPresenter(
            isPresented: isPresented,
            title: String(localized: "Import to On My Device?"),
            message: String(
              localized:
                "These files will be added to your local library. You can switch to On My Device anytime from the server list."
            ),
            confirmTitle: String(localized: "Import"),
            cancelTitle: String(localized: "Cancel"),
            onConfirm: {
              isPresented = false
              coordinator.confirmServerImport(owner: windowId)
            },
            onCancel: {
              isPresented = false
              coordinator.cancelServerImport(owner: windowId)
            },
            onExternalDismiss: {
              releaseClaim()
            }
          )
        }
        .onAppear { claimIfNeeded() }
        .onDisappear { releaseClaim() }
        .onChange(of: scenePhase) { _, phase in handleScenePhase(phase) }
        .onChange(of: coordinator.showServerImportPrompt) { _, _ in claimIfNeeded() }
        .onChange(of: coordinator.promptOwnerId) { _, _ in claimIfNeeded() }
    #else
      content
        .onAppear { claimIfNeeded() }
        .onDisappear { releaseClaim() }
        .onChange(of: scenePhase) { _, phase in handleScenePhase(phase) }
        .onChange(of: coordinator.showServerImportPrompt) { _, _ in claimIfNeeded() }
        .onChange(of: coordinator.promptOwnerId) { _, _ in claimIfNeeded() }
        .alert(
          String(localized: "Import to On My Device?"),
          isPresented: $isPresented
        ) {
          Button(String(localized: "Import")) {
            coordinator.confirmServerImport(owner: windowId)
          }
          Button(String(localized: "Cancel"), role: .cancel) {
            coordinator.cancelServerImport(owner: windowId)
          }
        } message: {
          Text(
            String(
              localized:
                "These files will be added to your local library. You can switch to On My Device anytime from the server list."
            ))
        }
    #endif
  }

  private func handleScenePhase(_ phase: ScenePhase) {
    if phase == .active {
      claimIfNeeded()
    } else if phase == .background {
      releaseClaim()
    }
  }

  private func claimIfNeeded() {
    guard scenePhase == .active, !isPresented,
      coordinator.claimServerImportPrompt(owner: windowId)
    else { return }
    isPresented = true
  }

  private func releaseClaim() {
    coordinator.releaseServerImportPrompt(owner: windowId)
    isPresented = false
  }
}
