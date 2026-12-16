//
// ProtectedCoverView.swift
//

#if os(iOS)
  import SwiftUI

  struct ProtectedCoverView: View {
    let controller: ProtectedAccessController

    var body: some View {
      ZStack {
        PrivacyMask()

        if controller.coverShowsProgress {
          ProgressView()
        } else {
          VStack(spacing: 16) {
            Image(systemName: "lock.fill")
              .font(.largeTitle)
              .foregroundStyle(.secondary)
            Button(String(localized: "Unlock")) {
              controller.unlockLockedServer()
            }
            .adaptiveButtonStyle(.borderedProminent)
            Button(String(localized: "Switch to Fallback Server")) {
              controller.switchToFallbackServer()
            }
            .adaptiveButtonStyle(.bordered)
          }
          .disabled(controller.isAuthenticating)
        }
      }
      // Toasts only: error alerts stay with the main window's overlay.
      .overlay(alignment: .bottom) {
        NotificationToastStack()
          .padding(.horizontal, 8)
          .padding(.bottom, 64)
      }
    }
  }
#endif
