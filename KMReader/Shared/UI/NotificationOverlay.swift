//
// NotificationOverlay.swift
//
//

import SwiftUI

#if os(iOS)
  struct NotificationOverlay: View {
    @State private var errorManager = ErrorManager.shared

    var body: some View {
      let displayedError = errorManager.currentError
      VStack(alignment: .center) {
        Spacer()
        NotificationToastStack()
      }
      .frame(maxWidth: .infinity, maxHeight: .infinity)
      .padding(.horizontal, 8)
      .padding(.bottom, 64)
      // A SwiftUI alert on the root view would dismiss the cover or sheet above it.
      .background {
        TopmostAlertPresenter(
          isPresented: errorManager.hasAlert,
          title: String(localized: "error.title"),
          message: displayedError?.description ?? String(localized: "error.unknown"),
          confirmTitle: String(localized: "Copy"),
          cancelTitle: String(localized: "OK"),
          onConfirm: { copyError(displayedError) },
          onCancel: { errorManager.vanishError(id: displayedError?.id) },
          onExternalDismiss: { errorManager.vanishError(id: displayedError?.id) }
        )
      }
    }

    private func copyError(_ error: AppError?) {
      PlatformHelper.generalPasteboard.string = error?.description
      errorManager.vanishError(id: error?.id)
      errorManager.notify(message: String(localized: "notification.copied"))
    }
  }

#elseif os(tvOS)
  // Keep alerts in the main view hierarchy so tvOS focus reliably lands on alert actions.
  struct NotificationOverlay: View {
    @State private var errorManager = ErrorManager.shared

    var body: some View {
      VStack(alignment: .center) {
        Spacer()
        NotificationToastStack()
      }
      .padding(.horizontal, 8)
      .padding(.bottom, 64)
      .alert(String(localized: "error.title"), isPresented: $errorManager.hasAlert) {
        Button(String(localized: "OK")) {
          ErrorManager.shared.vanishError()
        }
      } message: {
        if let error = errorManager.currentError {
          Text(verbatim: error.description)
        } else {
          Text(String(localized: "error.unknown"))
        }
      }
      .onExitCommand {
        guard errorManager.hasAlert else { return }
        ErrorManager.shared.vanishError()
      }
    }
  }

#elseif os(macOS)
  // macOS uses regular overlay approach since sheets behave differently
  struct NotificationOverlay: View {
    @State private var errorManager = ErrorManager.shared

    var body: some View {
      VStack(alignment: .center) {
        Spacer()
        NotificationToastStack()
      }
      .padding(.horizontal, 8)
      .padding(.bottom, 64)
      .alert(String(localized: "error.title"), isPresented: $errorManager.hasAlert) {
        Button(String(localized: "OK")) {
          ErrorManager.shared.vanishError()
        }
        Button(String(localized: "Copy")) {
          PlatformHelper.generalPasteboard.string = errorManager.currentError?.description
          ErrorManager.shared.notify(message: String(localized: "notification.copied"))
        }
      } message: {
        if let error = errorManager.currentError {
          Text(verbatim: error.description)
        } else {
          Text(String(localized: "error.unknown"))
        }
      }
    }
  }
#endif
