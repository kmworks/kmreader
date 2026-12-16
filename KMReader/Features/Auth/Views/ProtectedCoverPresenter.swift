//
// ProtectedCoverPresenter.swift
//

#if os(iOS)
  import SwiftUI

  /// Shows the cover in a window above this scene, so it also hides the reader
  /// cover, sheets and alerts.
  struct ProtectedCoverPresenter: UIViewRepresentable {
    let controller: ProtectedAccessController
    let isPresented: Bool

    func makeUIView(context: Context) -> ProtectedCoverAnchorView {
      ProtectedCoverAnchorView(controller: controller)
    }

    func updateUIView(_ view: ProtectedCoverAnchorView, context: Context) {
      view.isPresented = isPresented
    }

    static func dismantleUIView(_ view: ProtectedCoverAnchorView, coordinator: ()) {
      view.isPresented = false
    }
  }
#endif
