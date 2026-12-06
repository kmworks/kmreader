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
      view.onWindowChange = { [weak coordinator = context.coordinator, weak view] in
        guard let view else { return }
        coordinator?.update(from: view)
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
      var onWindowChange: (() -> Void)?

      override func didMoveToWindow() {
        super.didMoveToWindow()
        onWindowChange?()
      }
    }

    @MainActor
    final class Coordinator: NSObject {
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

      func update(from anchor: UIView) {
        if isPresented {
          presentIfNeeded(from: anchor)
        } else {
          dismissIfNeeded()
        }
      }

      private func presentIfNeeded(from anchor: UIView) {
        guard isPresented, presentedAlert == nil, anchor.window != nil,
          var topVC = anchor.window?.rootViewController
        else { return }
        while let presented = topVC.presentedViewController {
          topVC = presented
        }
        let alert = UIAlertController(title: title, message: message, preferredStyle: .alert)
        alert.addAction(
          UIAlertAction(title: confirmTitle, style: .default) { [weak self] _ in
            self?.onConfirm()
          })
        alert.addAction(
          UIAlertAction(title: cancelTitle, style: .cancel) { [weak self] _ in
            self?.onCancel()
          })
        presentedAlert = alert
        topVC.present(alert, animated: true)
      }

      func dismissIfNeeded() {
        guard let alert = presentedAlert else { return }
        presentedAlert = nil
        if alert.presentingViewController != nil {
          alert.dismiss(animated: true)
        }
      }
    }
  }
#endif
