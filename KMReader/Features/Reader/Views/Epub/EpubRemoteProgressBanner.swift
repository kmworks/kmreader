#if os(iOS) || os(macOS)
  import SwiftUI

  struct EpubRemoteProgressBanner: View {
    let offer: EpubRemoteProgressOffer
    let onJump: () -> Void
    let onIgnore: () -> Void

    var body: some View {
      VStack(alignment: .leading, spacing: 12) {
        VStack(alignment: .leading, spacing: 4) {
          HStack {
            Text("Reading Progress")
              .font(.footnote.weight(.semibold))
              .foregroundStyle(.secondary)
            Spacer(minLength: 8)
            closeButton
          }
          VStack(alignment: .leading, spacing: 4) {
            title
              .font(.headline)
            detail
              .font(.subheadline)
              .foregroundStyle(.secondary)
          }
          .accessibilityElement(children: .combine)
        }
        .lineLimit(2)
        .fixedSize(horizontal: false, vertical: true)
        actions
      }
      .frame(maxWidth: .infinity, alignment: .leading)
      .padding(16)
      .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 22, style: .continuous))
      .shadow(color: .black.opacity(0.15), radius: 16, y: 6)
      .frame(maxWidth: 480)
      .padding(.horizontal)
      .padding(.bottom, 8)
    }

    private var closeButton: some View {
      Button(action: onIgnore) {
        Image(systemName: AppIcon.close)
          .symbolVariant(.circle.fill)
          .symbolRenderingMode(.hierarchical)
          .font(.title3)
          .foregroundStyle(.secondary)
          .contentShape(Rectangle())
      }
      .adaptiveButtonStyle(.plain)
      .accessibilityLabel(Text("Dismiss"))
    }

    @ViewBuilder
    private var title: some View {
      if let total = offer.totalProgression {
        let percent = total.formatted(.percent.precision(.fractionLength(0)))
        if let deviceName = offer.deviceName {
          Text("Read to \(percent) on \(deviceName)")
        } else {
          Text("Read to \(percent) on another device")
        }
      } else if let deviceName = offer.deviceName {
        Text("Newer progress from \(deviceName)")
      } else {
        Text("Newer progress from another device")
      }
    }

    private var detail: some View {
      Text(
        verbatim: "\(offer.chapterTitle) · \(offer.modified.formatted(.relative(presentation: .named)))"
      )
    }

    private var actions: some View {
      HStack {
        Button(action: onIgnore) {
          Text("Ignore")
        }
        .adaptiveButtonStyle(.bordered)
        Spacer(minLength: 8)
        Button(action: onJump) {
          Text("Jump")
        }
        .adaptiveButtonStyle(.borderedProminent)
      }
    }
  }
#endif
