#if os(iOS) || os(macOS)
  import SwiftUI
  import Translation

  /// Hosts the system translation popover (iOS 17.4+ / macOS 14.4+) anchored to
  /// the CoreText selection, scoping observation of `presenter` away from the
  /// reader view.
  struct CoreTextTranslationModifier: ViewModifier {
    @Bindable var presenter: CoreTextTranslationPresenter

    func body(content: Content) -> some View {
      Group {
        if #available(iOS 17.4, macOS 14.4, *) {
          content.translationPresentation(
            isPresented: $presenter.isPresented,
            text: presenter.text,
            attachmentAnchor: .rect(.rect(presenter.anchor))
          )
        } else {
          content
        }
      }
      .onDisappear { presenter.dismiss() }
    }
  }
#endif
