//
// View+StatusBar.swift
//
//

#if os(iOS)
  import SwiftUI

  extension View {
    /// Single owner of status bar visibility. iOS 27 moved the status bar into
    /// the toolbar placement system and soft-deprecated `statusBarHidden(_:)`;
    /// earlier versions keep using it.
    @ViewBuilder
    func showsStatusBar(_ visible: Bool) -> some View {
      if #available(iOS 27.0, *) {
        self.toolbarVisibility(visible ? .visible : .hidden, for: .statusBar)
      } else {
        self.statusBarHidden(!visible)
      }
    }
  }
#endif
