//
// PrivacyMask.swift
//

import SwiftUI

/// Full-screen mask that keeps covered content unreadable.
struct PrivacyMask: View {
  var body: some View {
    Rectangle()
      // Thinner materials leave the page legible, thicker ones turn black in dark mode.
      .fill(.regularMaterial)
      .ignoresSafeArea()
  }
}
