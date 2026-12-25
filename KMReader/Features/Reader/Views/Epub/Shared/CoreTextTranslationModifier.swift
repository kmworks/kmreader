#if os(iOS) || os(macOS)
  import SwiftUI
  import Translation

  /// Hosts the system translation popover anchored to the CoreText selection,
  /// scoping observation of `presenter` away from the reader view.
  struct CoreTextTranslationModifier: ViewModifier {
    @Bindable var presenter: CoreTextTranslationPresenter

    func body(content: Content) -> some View {
      content
        .translationPresentation(
          isPresented: $presenter.isPresented,
          text: presenter.text,
          attachmentAnchor: .rect(.rect(presenter.anchor))
        )
        .onDisappear { presenter.dismiss() }
    }
  }
#endif
