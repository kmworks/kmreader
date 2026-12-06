//
// TopmostAlertPresenter.swift
//
//

#if os(iOS)
  import SwiftUI
  import UIKit

  /// Presents a UIKit alert from the window's top-most presented controller so
  /// it appears above full-screen covers (such as the reader) and sheets.
  struct TopmostAlertPresenter: UIViewRepresentable {
    let isPresented: Bool
    let title: String
    let message: String
    let confirmTitle: String
    let cancelTitle: String
    let onConfirm: () -> Void
    let onCancel: () -> Void

    func makeCoordinator() -> Coordinator {
      Coordinator()
    }

    func makeUIView(context: Context) -> AnchorView {
      let view = AnchorView()
      view.isUserInteractionEnabled = false
      view.onWindowChange = { [weak coordinator = context.coordinator] window in
        coordinator?.windowDidChange(window)
      }
      return view
    }

    func updateUIView(_ uiView: AnchorView, context: Context) {
      context.coordinator.configure(
        isPresented: isPresented,
        title: title,
        message: message,
        confirmTitle: confirmTitle,
        cancelTitle: cancelTitle,
        onConfirm: onConfirm,
        onCancel: onCancel
      )
      context.coordinator.update(from: uiView)
    }

    static func dismantleUIView(_ uiView: AnchorView, coordinator: Coordinator) {
      uiView.onWindowChange = nil
      coordinator.dismissIfNeeded()
    }

    final class AnchorView: UIView {
      var onWindowChange: ((UIWindow?) -> Void)?

      override func didMoveToWindow() {
        super.didMoveToWindow()
        onWindowChange?(window)
      }
    }

    @MainActor
    final class Coordinator: NSObject {
      private weak var window: UIWindow?
      private var presentedAlert: UIAlertController?
      private var isPresented = false
      private var title = ""
      private var message = ""
      private var confirmTitle = ""
      private var cancelTitle = ""
      private var onConfirm: () -> Void = {}
      private var onCancel: () -> Void = {}

      func configure(
        isPresented: Bool,
        title: String,
        message: String,
        confirmTitle: String,
        cancelTitle: String,
        onConfirm: @escaping () -> Void,
        onCancel: @escaping () -> Void
      ) {
        self.isPresented = isPresented
        self.title = title
        self.message = message
        self.confirmTitle = confirmTitle
        self.cancelTitle = cancelTitle
        self.onConfirm = onConfirm
        self.onCancel = onCancel
      }

      func windowDidChange(_ newWindow: UIWindow?) {
        // fullScreenCover may detach the anchor from the hierarchy; keep the window.
        if let newWindow {
          window = newWindow
        }
        updatePresentation()
      }

      func update(from anchor: UIView) {
        if let newWindow = anchor.window {
          window = newWindow
        }
        updatePresentation()
      }

      private func updatePresentation() {
        if isPresented {
          if let alert = presentedAlert,
            alert.presentingViewController == nil,
            !alert.isBeingPresented
          {
            presentedAlert = nil
          }
          presentIfNeeded()
        } else {
          dismissIfNeeded()
        }
      }

      private func presentIfNeeded() {
        guard isPresented, presentedAlert == nil, let window,
          var topVC = window.rootViewController
        else { return }
        while let presented = topVC.presentedViewController {
          topVC = presented
        }
        guard !topVC.isBeingDismissed else { return }

        let alert = UIAlertController(title: title, message: message, preferredStyle: .alert)
        alert.addAction(
          UIAlertAction(title: confirmTitle, style: .default) { [weak self] _ in
            self?.presentedAlert = nil
            self?.onConfirm()
          })
        alert.addAction(
          UIAlertAction(title: cancelTitle, style: .cancel) { [weak self] _ in
            self?.presentedAlert = nil
            self?.onCancel()
          })
        presentedAlert = alert

        if let transition = topVC.transitionCoordinator {
          transition.animate(alongsideTransition: nil) { [weak self, weak topVC, weak alert] _ in
            guard let self, let topVC, let alert,
              self.isPresented, self.presentedAlert === alert
            else { return }
            topVC.present(alert, animated: true)
          }
        } else {
          topVC.present(alert, animated: true)
        }
      }

      func dismissIfNeeded() {
        guard let alert = presentedAlert else { return }
        presentedAlert = nil
        let dismissAction = { [weak alert] in
          guard let alert,
            alert.presentingViewController != nil || alert.isBeingPresented
          else { return }
          alert.dismiss(animated: true)
        }
        if alert.isBeingPresented, let transition = alert.transitionCoordinator {
          transition.animate(alongsideTransition: nil) { _ in dismissAction() }
        } else {
          dismissAction()
        }
      }
    }
  }
#endif
