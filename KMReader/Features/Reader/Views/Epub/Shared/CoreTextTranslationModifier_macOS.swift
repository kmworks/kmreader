#if os(macOS)
  import SwiftUI
  import Translation

  /// Hosts the system translation popover (macOS 14.4+) anchored to the CoreText
  /// selection, scoping observation of `presenter` away from the reader view.
  struct CoreTextTranslationModifier_macOS: ViewModifier {
    let presenter: CoreTextTranslationPresenter

    func body(content: Content) -> some View {
      @Bindable var presenter = presenter
      return Group {
        if #available(macOS 14.4, *) {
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
