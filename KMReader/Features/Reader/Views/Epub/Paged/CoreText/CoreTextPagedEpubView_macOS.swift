#if os(macOS)
  import SwiftUI

  struct CoreTextPagedEpubView: NSViewControllerRepresentable {
    let viewModel: EpubReaderViewModel
    let preferences: EpubThemePreferences
    let colorScheme: ColorScheme
    let animatePageTransitions: Bool
    let overlayPreferences: EpubOverlayPreferences
    let showingControls: Bool
    let bookTitle: String?
    let translationPresenter: CoreTextTranslationPresenter
    let onCenterTap: () -> Void
    let onEndReached: () -> Void

    func makeNSViewController(context: Context) -> CoreTextPagedEpubViewController_macOS {
      CoreTextPagedEpubViewController_macOS(
        viewModel: viewModel,
        preferences: preferences,
        colorScheme: colorScheme,
        animatePageTransitions: animatePageTransitions,
        overlayPreferences: overlayPreferences,
        showingControls: showingControls,
        bookTitle: bookTitle,
        translationPresenter: translationPresenter,
        onCenterTap: onCenterTap,
        onEndReached: onEndReached
      )
    }

    func updateNSViewController(_ controller: CoreTextPagedEpubViewController_macOS, context: Context) {
      controller.configure(
        preferences: preferences,
        colorScheme: colorScheme,
        animatePageTransitions: animatePageTransitions,
        overlayPreferences: overlayPreferences,
        showingControls: showingControls,
        bookTitle: bookTitle,
        onCenterTap: onCenterTap,
        onEndReached: onEndReached
      )
    }
  }
#endif
