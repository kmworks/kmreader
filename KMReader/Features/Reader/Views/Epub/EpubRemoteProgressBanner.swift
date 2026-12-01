#if os(iOS) || os(macOS)
  import SwiftUI

  struct EpubRemoteProgressBanner: View {
    let hasRemotePosition: Bool
    let onJump: () -> Void
    let onContinue: () -> Void

    var body: some View {
      HStack(spacing: 8) {
        Image(systemName: AppIcon.refresh)
          .foregroundStyle(.secondary)
        Group {
          if hasRemotePosition {
            Text("New reading position")
          } else {
            Text("Sync unavailable")
          }
        }
        .lineLimit(1)
        Spacer(minLength: 0)
        if hasRemotePosition {
          Button(action: onJump) {
            Text("Jump")
              .fontWeight(.semibold)
              .fixedSize(horizontal: true, vertical: false)
              .padding(8)
              .contentShape(Rectangle())
          }
          .adaptiveButtonStyle(.plain)
          .accessibilityLabel(Text("Go to Synced Position"))
        }
        Button(action: onContinue) {
          Image(systemName: AppIcon.close)
            .foregroundStyle(.secondary)
            .padding(8)
            .contentShape(Rectangle())
        }
        .adaptiveButtonStyle(.plain)
        .accessibilityLabel(Text("Continue Here"))
      }
      .font(.subheadline)
      .padding(.leading)
      .padding(.trailing, 4)
      .padding(.vertical, 4)
      .background(.regularMaterial, in: Capsule())
      .padding(.horizontal)
      .padding(.bottom, 8)
    }
  }
#endif
