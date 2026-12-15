//
// PrivacyMask.swift
//

import SwiftUI

/// Full-screen mask that keeps covered content unreadable.
struct PrivacyMask: View {
  var body: some View {
    Rectangle()
      .fill(.regularMaterial)
      .ignoresSafeArea()
  }
}
