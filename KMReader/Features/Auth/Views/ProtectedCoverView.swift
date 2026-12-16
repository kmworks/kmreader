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
        } else if controller.isCoverPresented {
          VStack(spacing: 16) {
            Image(systemName: "lock")
              .symbolVariant(.fill)
              .font(.largeTitle)
              .foregroundStyle(.secondary)
            Button(String(localized: "Unlock")) {
              controller.unlockLockedServer()
            }
            .adaptiveButtonStyle(.borderedProminent)
            Button(String(localized: "Switch to On My Device")) {
              controller.leaveLockedServer()
            }
            .adaptiveButtonStyle(.bordered)
          }
          .disabled(controller.isAuthenticating)
        }
      }
      // Global toasts can include server names, book titles and Undo actions.
      .overlay(alignment: .bottom) {
        if let notice = controller.authenticationNotice {
          NotificationToastView(notification: notice)
            .id(notice.id)
            .padding(.horizontal, 8)
            .padding(.bottom, 64)
        }
      }
    }
  }
#endif
