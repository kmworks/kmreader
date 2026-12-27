//
// WebPubPagedScrollView.swift
//
//

#if os(iOS)
  import SwiftUI
  import UIKit
  import WebKit

  /// A SwiftUI view that displays EPUB content in paged mode with swipe scrolling.
  /// Uses a single WKWebView and horizontal pagination.
  struct WebPubPagedScrollView: UIViewControllerRepresentable {
    @Bindable var viewModel: EpubReaderViewModel
    let animatePageTransitions: Bool
    let preferences: EpubThemePreferences
    let colorScheme: ColorScheme
    let onEndReached: (ReaderNavigationAction) -> Void

    func makeCoordinator() -> Coordinator {
      Coordinator(self)
    }

    func makeUIViewController(context: Context) -> PagedScrollEpubViewController {
      let chapterIndex = viewModel.currentChapterIndex
      let pageIndex = viewModel.currentPageIndex
      let theme = preferences.resolvedTheme(for: colorScheme)
      let fontPath = preferences.fontFamily.fontName.flatMap { CustomFontStore.shared.getFontPath(for: $0) }
      let readiumPayload = preferences.makeReadiumPayload(
        theme: theme,
        fontPath: fontPath,
        rootURL: viewModel.resourceRootURL,
        viewportSize: viewModel.resolvedViewportSize
      )

      let vc = PagedScrollEpubViewController(
        viewModel: viewModel,
        chapterURL: viewModel.chapterURL(at: chapterIndex),
        chapterMediaType: viewModel.chapterMediaType(at: chapterIndex),
        rootURL: viewModel.resourceRootURL,
        mediaTypesByRelativePath: viewModel.mediaTypesByRelativePath,
        containerInsets: viewModel.containerInsetsForLabels().uiEdgeInsets,
        theme: theme,
        contentCSS: readiumPayload.css,
        readiumProperties: readiumPayload.properties,
        publicationLanguage: viewModel.publicationLanguage,
        publicationReadingProgression: viewModel.publicationReadingProgression,
        animatePageTransitions: animatePageTransitions,
        chapterIndex: chapterIndex,
        initialSubPageIndex: pageIndex,
        destination: viewModel.navigationRequest?.destination,
        totalChapters: viewModel.chapterCount,
        useSafeArea: viewModel.useSafeArea
      )

      vc.onEndReached = onEndReached
      vc.onChapterNavigationNeeded = { [weak viewModel] targetChapterIndex, input in
        guard let viewModel = viewModel else { return }

        viewModel.navigateToPage(
          chapterIndex: targetChapterIndex,
          pageIndex: targetChapterIndex < viewModel.currentChapterIndex ? -1 : 0, input: input
        )
      }
      vc.navigationID = viewModel.navigationID
      vc.onPageDidChange = { [weak viewModel] landing in
        viewModel?.receiveLanding(landing)
      }
      vc.onPageCountReady = { [weak viewModel] chapterIndex, pageCount, navigationID in
        guard let viewModel, viewModel.navigationID == navigationID else { return }
        viewModel.updateChapterPageCount(pageCount, for: chapterIndex)
      }
      vc.onDocumentLoadFailed = { [weak viewModel] error, index, rootURL in
        viewModel?.reportDocumentLoadFailure(error, chapterIndex: index, rootURL: rootURL)
      }
      vc.onLinkTap = { [weak viewModel] url in
        viewModel?.navigateToURL(url)
      }
      vc.onViewImage = { [weak viewModel] target in
        viewModel?.presentImageViewer(target)
      }
      vc.requiresFullExtentProvider = { [weak viewModel] chapterIndex in
        viewModel?.navigationRequiresFullExtent(for: chapterIndex) ?? false
      }
      vc.pendingAnchorProvider = { [weak viewModel] chapterIndex in
        viewModel?.pendingAnchorNavigation(for: chapterIndex)
      }

      context.coordinator.viewController = vc

      return vc
    }

    func updateUIViewController(_ uiViewController: PagedScrollEpubViewController, context: Context) {
      context.coordinator.parent = self
      uiViewController.onEndReached = onEndReached

      let chapterIndex = viewModel.targetChapterIndex ?? uiViewController.currentChapterIndex
      let containerInsets = viewModel.containerInsetsForLabels().uiEdgeInsets
      let theme = preferences.resolvedTheme(for: colorScheme)

      let fontPath = preferences.fontFamily.fontName.flatMap { CustomFontStore.shared.getFontPath(for: $0) }
      let readiumPayload = preferences.makeReadiumPayload(
        theme: theme,
        fontPath: fontPath,
        rootURL: viewModel.resourceRootURL,
        viewportSize: viewModel.resolvedViewportSize
      )

      uiViewController.configure(
        chapterURL: viewModel.chapterURL(at: chapterIndex),
        chapterMediaType: viewModel.chapterMediaType(at: chapterIndex),
        rootURL: viewModel.resourceRootURL,
        mediaTypesByRelativePath: viewModel.mediaTypesByRelativePath,
        containerInsets: containerInsets,
        theme: theme,
        contentCSS: readiumPayload.css,
        readiumProperties: readiumPayload.properties,
        publicationLanguage: viewModel.publicationLanguage,
        publicationReadingProgression: viewModel.publicationReadingProgression,
        animatePageTransitions: animatePageTransitions,
        chapterIndex: chapterIndex,
        navigationID: viewModel.navigationID,
        navigationRequest: viewModel.navigationRequest,
        totalChapters: viewModel.chapterCount,
        useSafeArea: viewModel.useSafeArea
      )
    }

    class Coordinator: NSObject {
      var parent: WebPubPagedScrollView
      weak var viewController: PagedScrollEpubViewController?

      init(_ parent: WebPubPagedScrollView) {
        self.parent = parent
      }
    }
  }
#endif
