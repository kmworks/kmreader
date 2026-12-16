//
// ProtectedCoverAnchorView.swift
//

#if os(iOS)
  import SwiftUI
  import UIKit

  final class ProtectedCoverAnchorView: UIView {
    private let controller: ProtectedAccessController
    private var coverWindow: UIWindow?

    var isPresented = false {
      didSet { updateCoverWindow() }
    }

    init(controller: ProtectedAccessController) {
      self.controller = controller
      super.init(frame: .zero)
      isUserInteractionEnabled = false
    }

    required init?(coder: NSCoder) {
      fatalError("init(coder:) is not supported")
    }

    override func didMoveToWindow() {
      super.didMoveToWindow()
      updateCoverWindow()
    }

    private func updateCoverWindow() {
      guard isPresented else {
        guard let coverWindow else { return }
        coverWindow.isHidden = true
        self.coverWindow = nil
        // Hand keyboard focus back to the content underneath.
        window?.makeKey()
        return
      }
      guard coverWindow == nil, let scene = window?.windowScene else { return }

      let host = UIHostingController(rootView: ProtectedCoverView(controller: controller))
      host.view.backgroundColor = .clear
      let cover = UIWindow(windowScene: scene)
      cover.windowLevel = .alert + 1
      cover.rootViewController = host
      cover.accessibilityViewIsModal = true
      // Key, so keyboard and volume page turns stop reaching the reader underneath.
      cover.makeKeyAndVisible()
      coverWindow = cover
    }
  }
#endif
