//
// ProtectedCoverAnchorView.swift
//

#if os(iOS)
  import SwiftUI
  import UIKit

  final class ProtectedCoverAnchorView: UIView {
    private let model: ProtectedCoverModel
    private var coverWindow: UIWindow?

    var isPresented = false {
      didSet { updateCoverWindow() }
    }

    init(model: ProtectedCoverModel) {
      self.model = model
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
        coverWindow?.isHidden = true
        coverWindow = nil
        return
      }
      guard coverWindow == nil, let scene = window?.windowScene else { return }

      let host = UIHostingController(rootView: ProtectedCoverView(model: model))
      host.view.backgroundColor = .clear
      let cover = UIWindow(windowScene: scene)
      cover.windowLevel = .alert + 1
      cover.rootViewController = host
      cover.accessibilityViewIsModal = true
      cover.isHidden = false
      coverWindow = cover
    }
  }
#endif
