//
// ExternalImportPromptHost.swift
//
//

import SwiftUI

/// Hosts the Open-In confirmation alert per main window. Only the window
/// holding the coordinator's claim presents the alert; if that window closes
/// while the prompt is still unanswered, another visible window takes over.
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
    content
      .onAppear {
        coordinator.registerPromptWindow(windowId)
        claimIfNeeded()
      }
      .onDisappear {
        coordinator.unregisterPromptWindow(windowId)
        isPresented = false
      }
      .onChange(of: scenePhase) { _, phase in
        if phase == .active {
          coordinator.reclaimStalePromptIfNeeded()
          claimIfNeeded()
        }
      }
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
  }

  private func claimIfNeeded() {
    guard !isPresented, coordinator.claimServerImportPrompt(owner: windowId) else { return }
    isPresented = true
  }
}
