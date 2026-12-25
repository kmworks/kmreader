//
// View+TextSelection.swift
//
//

import SwiftUI

extension View {
  @ViewBuilder
  func textSelectionIfAvailable() -> some View {
    #if os(tvOS)
      self
    #else
      // Without its own shape, selectable text also claims touches just outside its frame
      // and blocks part of the control above it.
      self.textSelection(.enabled)
        .contentShape(Rectangle())
    #endif
  }
}
