#if os(macOS)
  import SwiftUI

  struct CoreTextScrolledEpubView: NSViewControllerRepresentable {
    let viewModel: EpubReaderViewModel
    let preferences: EpubThemePreferences
    let colorScheme: ColorScheme
    let tapScrollPercentage: Double
    let animateTapTurns: Bool
    let overlayPreferences: EpubOverlayPreferences
    let showingControls: Bool
    let bookTitle: String?
    let translationPresenter: CoreTextTranslationPresenter
    let onCenterTap: () -> Void
    let onEndReached: () -> Void

    func makeNSViewController(context: Context) -> CoreTextScrolledEpubViewController_macOS {
      CoreTextScrolledEpubViewController_macOS(
        viewModel: viewModel,
        preferences: preferences,
        colorScheme: colorScheme,
        tapScrollPercentage: tapScrollPercentage,
        animateTapTurns: animateTapTurns,
        overlayPreferences: overlayPreferences,
        showingControls: showingControls,
        bookTitle: bookTitle,
        translationPresenter: translationPresenter,
        onCenterTap: onCenterTap,
        onEndReached: onEndReached
      )
    }

    func updateNSViewController(_ controller: CoreTextScrolledEpubViewController_macOS, context: Context) {
      controller.configure(
        preferences: preferences,
        colorScheme: colorScheme,
        tapScrollPercentage: tapScrollPercentage,
        animateTapTurns: animateTapTurns,
        overlayPreferences: overlayPreferences,
        showingControls: showingControls,
        bookTitle: bookTitle,
        onCenterTap: onCenterTap,
        onEndReached: onEndReached
      )
    }
  }
#endif
