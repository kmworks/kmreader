#if os(iOS) || os(macOS)
  import SwiftUI

  struct EpubRemoteProgressBanner: View {
    let viewModel: EpubReaderViewModel

    var body: some View {
      VStack(alignment: .leading, spacing: 12) {
        Group {
          if viewModel.remoteProgressionOffer != nil {
            Text("A newer reading position is available.")
          } else {
            Text("Unable to check the synced reading position.")
          }
        }
        .font(.subheadline)
        ViewThatFits(in: .horizontal) {
          HStack {
            keepButton
            resumeButton
          }
          VStack(alignment: .leading) {
            keepButton
            resumeButton
          }
        }
      }
      .padding()
      .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 16))
      .padding()
      .disabled(viewModel.navigationRequest != nil)
    }

    private var keepButton: some View {
      Button("Continue Here") { viewModel.keepLocalProgression() }
        .adaptiveButtonStyle(.bordered)
    }

    private var resumeButton: some View {
      Group {
        if viewModel.remoteProgressionOffer != nil {
          Button("Go to Synced Position") { viewModel.acceptRemoteProgression() }
            .adaptiveButtonStyle(.borderedProminent)
        }
      }
    }
  }
#endif
