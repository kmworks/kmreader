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
    let onExternalDismiss: () -> Void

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
        onCancel: onCancel,
        onExternalDismiss: onExternalDismiss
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

    final class AlertController: UIAlertController {
      var didSelectAction = false
      /// Rebound alongside `title`/`message` when a newer value replaces the
      /// visible alert, so its buttons always act on the text the user sees.
      var onConfirm: (() -> Void)?
      var onCancel: (() -> Void)?
      var onDismissedWithoutAction: (() -> Void)?

      override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        // A button's action runs only after this callback, so judge once it had its turn.
        DispatchQueue.main.async { [self] in
          if !didSelectAction {
            onDismissedWithoutAction?()
          }
        }
      }
    }

    @MainActor
    final class Coordinator: NSObject {
      private weak var window: UIWindow?
      private var presentedAlert: AlertController?
      private var isPresented = false
      private var title = ""
      private var message = ""
      private var confirmTitle = ""
      private var cancelTitle = ""
      private var onConfirm: () -> Void = {}
      private var onCancel: () -> Void = {}
      private var onExternalDismiss: () -> Void = {}

      func configure(
        isPresented: Bool,
        title: String,
        message: String,
        confirmTitle: String,
        cancelTitle: String,
        onConfirm: @escaping () -> Void,
        onCancel: @escaping () -> Void,
        onExternalDismiss: @escaping () -> Void
      ) {
        self.isPresented = isPresented
        self.title = title
        self.message = message
        self.confirmTitle = confirmTitle
        self.cancelTitle = cancelTitle
        self.onConfirm = onConfirm
        self.onCancel = onCancel
        self.onExternalDismiss = onExternalDismiss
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
          if let alert = presentedAlert {
            if alert.isBeingDismissed || (alert.presentingViewController == nil && !alert.isBeingPresented) {
              // On its way out: leave it untouched and let `presentIfNeeded`
              // present the new value once the dismissal finishes.
              presentedAlert = nil
            } else {
              alert.title = title
              alert.message = message
              alert.onConfirm = onConfirm
              alert.onCancel = onCancel
            }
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
        if topVC.isBeingDismissed {
          // Retry once the in-flight dismissal finishes instead of dropping the prompt.
          if let transition = topVC.transitionCoordinator {
            transition.animate(alongsideTransition: nil) { [weak self] _ in
              self?.presentIfNeeded()
            }
          } else {
            DispatchQueue.main.async { [weak self] in
              self?.presentIfNeeded()
            }
          }
          return
        }

        let alert = AlertController(title: title, message: message, preferredStyle: .alert)
        alert.onConfirm = onConfirm
        alert.onCancel = onCancel
        alert.onDismissedWithoutAction = { [weak self, weak alert] in
          guard let self, let alert, self.presentedAlert === alert else { return }
          self.presentedAlert = nil
          if self.isPresented {
            self.onExternalDismiss()
          }
        }
        alert.addAction(
          UIAlertAction(title: confirmTitle, style: .default) { [weak self, weak alert] _ in
            guard let alert else { return }
            alert.didSelectAction = true
            if self?.presentedAlert === alert {
              self?.presentedAlert = nil
            }
            alert.onConfirm?()
          })
        alert.addAction(
          UIAlertAction(title: cancelTitle, style: .cancel) { [weak self, weak alert] _ in
            guard let alert else { return }
            alert.didSelectAction = true
            if self?.presentedAlert === alert {
              self?.presentedAlert = nil
            }
            alert.onCancel?()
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
