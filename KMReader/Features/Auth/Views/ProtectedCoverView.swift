//
// ProtectedCoverView.swift
//

#if os(iOS)
  import SwiftUI

  struct ProtectedCoverView: View {
    let model: ProtectedCoverModel

    var body: some View {
      ZStack {
        Rectangle()
          .fill(.ultraThickMaterial)
          .ignoresSafeArea()

        if model.showsProgress {
          ProgressView()
        } else {
          VStack(spacing: 16) {
            Image(systemName: "lock.fill")
              .font(.largeTitle)
              .foregroundStyle(.secondary)
            Button(String(localized: "Unlock")) {
              model.requestedAction = .unlock
            }
            .adaptiveButtonStyle(.borderedProminent)
            Button(String(localized: "Switch to Fallback Server")) {
              model.requestedAction = .switchServer
            }
            .adaptiveButtonStyle(.bordered)
          }
        }
      }
    }
  }
#endif
