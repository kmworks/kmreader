#if os(macOS)
  import AppKit
  import QuartzCore
  import SwiftUI
  import YueduCoreText

  /// macOS CoreText EPUB paged host. Mirrors the iOS paged navigation contract
  /// (commit only measured landings through `EpubReaderViewModel`) while using
  /// the macOS reader chrome (`WebPubInfoOverlaySupport.AppKitOverlay`,
  /// `onCenterTap`) and AppKit input (click zones, trackpad swipes, selection).
  @MainActor
  final class CoreTextPagedEpubViewController_macOS: NSViewController {
    private let viewModel: EpubReaderViewModel
    private var preferences: EpubThemePreferences
    private var colorScheme: ColorScheme
    private var animatePageTransitions: Bool
    private var overlayPreferences: EpubOverlayPreferences
    private var showingControls: Bool
    private var bookTitle: String?
    private var onCenterTap: () -> Void
    private var onEndReached: (ReaderNavigationAction) -> Void

    private let surfaceView = CoreTextDisplayListView_macOS()
    private var loadingIndicator: NSProgressIndicator?
    private var errorView: CoreTextChapterErrorView?
    private var infoOverlay: WebPubInfoOverlaySupport.AppKitOverlay?
    private var surfaceConstraints:
      (
        top: NSLayoutConstraint, leading: NSLayoutConstraint,
        trailing: NSLayoutConstraint, bottom: NSLayoutConstraint
      )?

    private var layoutTask: Task<Void, Never>?
    private var layoutOperation: CoreTextEpubLayoutOperation?
    private var layoutGeneration = 0
    private var sourceText = ""
    private var anchorOffsets: [String: Int] = [:]
    private var chapterIsVertical = false
    private var searchRange: NSRange?
    private var displayLists: [DisplayList] = []
    private var linkRegions: [LinkInteractionRegionSet] = []
    private var chapterLoadFailed = false
    private var navigationID = UUID()
    private var currentChapterIndex: Int
    private var currentPageIndex: Int
    /// Source character that marks the reader's place in the current chapter,
    /// kept across relayouts until the reader moves to another page.
    private var placeOffset: Int?
    private var isContentReady = false
    private var lastLayoutSize: CGSize = .zero

    init(
      viewModel: EpubReaderViewModel,
      preferences: EpubThemePreferences,
      colorScheme: ColorScheme,
      animatePageTransitions: Bool,
      overlayPreferences: EpubOverlayPreferences,
      showingControls: Bool,
      bookTitle: String?,
      onCenterTap: @escaping () -> Void,
      onEndReached: @escaping (ReaderNavigationAction) -> Void
    ) {
      self.viewModel = viewModel
      self.preferences = preferences
      self.colorScheme = colorScheme
      self.animatePageTransitions = animatePageTransitions
      self.overlayPreferences = overlayPreferences
      self.showingControls = showingControls
      self.bookTitle = bookTitle
      self.onCenterTap = onCenterTap
      self.onEndReached = onEndReached
      self.currentChapterIndex = viewModel.currentChapterIndex
      self.currentPageIndex = viewModel.currentPageIndex
      super.init(nibName: nil, bundle: nil)
    }

    required init?(coder: NSCoder) {
      fatalError("init(coder:) has not been implemented")
    }

    deinit {
      layoutTask?.cancel()
      layoutOperation = nil
    }

    private var theme: ReaderTheme {
      preferences.resolvedTheme(for: colorScheme)
    }

    private var paginationLayout: WebPubPaginationLayout {
      WebPubPaginationLayout.resolve(
        language: viewModel.publicationLanguage,
        readingProgression: viewModel.publicationReadingProgression,
        forceVertical: chapterIsVertical
      )
    }

    private var displayedPageCount: Int {
      chapterLoadFailed ? 1 : max(1, displayLists.count)
    }

    override func loadView() {
      let rootView = NSView(frame: .zero)
      rootView.wantsLayer = true
      view = rootView
    }

    override func viewDidLoad() {
      super.viewDidLoad()
      view.layer?.backgroundColor = theme.platformBackgroundColor.cgColor

      surfaceView.wantsLayer = true
      surfaceView.layer?.backgroundColor = theme.platformBackgroundColor.cgColor
      surfaceView.translatesAutoresizingMaskIntoConstraints = false
      surfaceView.onLinkClick = { [weak self] point, input in self?.handleLinkClick(at: point, input: input) ?? false }
      surfaceView.onTapZone = { [weak self] point, input in self?.handleTapZone(at: point, input: input) }
      surfaceView.onDidEndLiveResize = { [weak self] in self?.reloadIfSizeChanged() }
      surfaceView.translationPresenter = viewModel.translationPresenter
      surfaceView.translationAnchorView = view
      surfaceView.speechLanguage = viewModel.publicationLanguage
      surfaceView.onHorizontalSwipe = { [weak self] deltaX, input in
        self?.handleHorizontalSwipe(deltaX: deltaX, input: input)
      }
      view.addSubview(surfaceView)

      let insets = viewModel.containerInsetsForLabels()
      let top = surfaceView.topAnchor.constraint(equalTo: view.topAnchor, constant: insets.top)
      let leading = surfaceView.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: insets.left)
      let trailing = view.trailingAnchor.constraint(equalTo: surfaceView.trailingAnchor, constant: insets.right)
      let bottom = view.bottomAnchor.constraint(equalTo: surfaceView.bottomAnchor, constant: insets.bottom)
      surfaceConstraints = (top, leading, trailing, bottom)
      NSLayoutConstraint.activate([top, leading, trailing, bottom])

      infoOverlay = WebPubInfoOverlaySupport.AppKitOverlay(
        containerView: view,
        topOffset: viewModel.labelTopOffset,
        bottomOffset: viewModel.labelBottomOffset,
        theme: theme
      )

      let indicator = NSProgressIndicator()
      indicator.style = .spinning
      indicator.controlSize = .regular
      indicator.isDisplayedWhenStopped = false
      indicator.translatesAutoresizingMaskIntoConstraints = false
      view.addSubview(indicator)
      NSLayoutConstraint.activate([
        indicator.centerXAnchor.constraint(equalTo: view.centerXAnchor),
        indicator.centerYAnchor.constraint(equalTo: view.centerYAnchor),
      ])
      loadingIndicator = indicator

      showLoading()
    }

    override func viewDidLayout() {
      super.viewDidLayout()
      // Live window resize lays out every frame; wait for it to end before re-paginating.
      guard !view.inLiveResize else { return }
      reloadIfSizeChanged()
    }

    private func reloadIfSizeChanged() {
      let size = surfaceView.bounds.size
      guard size.width > 0, size.height > 0 else { return }
      guard size != lastLayoutSize else { return }
      lastLayoutSize = size
      reloadChapter()
    }

    func configure(
      preferences: EpubThemePreferences,
      colorScheme: ColorScheme,
      animatePageTransitions: Bool,
      overlayPreferences: EpubOverlayPreferences,
      showingControls: Bool,
      bookTitle: String?,
      onCenterTap: @escaping () -> Void,
      onEndReached: @escaping (ReaderNavigationAction) -> Void
    ) {
      let layoutAppearanceChanged = preferences != self.preferences || colorScheme != self.colorScheme
      self.preferences = preferences
      self.colorScheme = colorScheme
      self.animatePageTransitions = animatePageTransitions
      self.overlayPreferences = overlayPreferences
      self.showingControls = showingControls
      self.bookTitle = bookTitle
      self.onCenterTap = onCenterTap
      self.onEndReached = onEndReached

      guard isViewLoaded else { return }
      view.layer?.backgroundColor = theme.platformBackgroundColor.cgColor
      surfaceView.layer?.backgroundColor = theme.platformBackgroundColor.cgColor
      errorView?.applyTheme(theme)
      infoOverlay?.apply(theme: theme)
      applyContainerInsets()
      updateOverlayLabels()

      let shouldLoadContent =
        !isContentReady && layoutTask == nil && !viewModel.isLoading && viewModel.hasContent
        && viewModel.errorMessage == nil
      if layoutAppearanceChanged || shouldLoadContent {
        reloadChapter()
      } else {
        navigateToTargetIfNeeded()
      }
    }

    private func applyContainerInsets() {
      guard let surfaceConstraints else { return }
      let insets = viewModel.containerInsetsForLabels()
      surfaceConstraints.top.constant = insets.top
      surfaceConstraints.leading.constant = insets.left
      surfaceConstraints.trailing.constant = insets.right
      surfaceConstraints.bottom.constant = insets.bottom
    }

    private func updateOverlayLabels() {
      let location = viewModel.pageLocation(chapterIndex: currentChapterIndex, pageIndex: max(0, currentPageIndex))
      let content = WebPubInfoOverlaySupport.content(
        flowStyle: .paged,
        bookTitle: bookTitle,
        chapterTitle: location?.title,
        totalProgression: location.flatMap { viewModel.totalProgression(location: $0, chapterProgress: nil) },
        currentPageIndex: currentPageIndex,
        totalPagesInChapter: displayedPageCount,
        showingControls: showingControls,
        isRTL: paginationLayout.usesReverseScrollLeft,
        overlayPreferences: overlayPreferences
      )
      infoOverlay?.update(content: content, animated: isContentReady)
    }

    private func showLoading() {
      isContentReady = false
      errorView?.removeFromSuperview()
      errorView = nil
      surfaceView.alphaValue = 0.01
      loadingIndicator?.startAnimation(nil)
      updateOverlayLabels()
    }

    private func showContent() {
      isContentReady = true
      loadingIndicator?.stopAnimation(nil)
      surfaceView.alphaValue = 1
    }

    private func showChapterError(_ error: Error) {
      surfaceView.cancelPendingTap()
      surfaceView.selectionController.clearSelection()
      chapterLoadFailed = true
      searchRange = nil
      sourceText = ""
      anchorOffsets = [:]
      displayLists = []
      linkRegions = []
      viewModel.markChapterLoadFailed(currentChapterIndex)
      surfaceView.displayList = nil
      surfaceView.searchRange = nil

      let errorView = CoreTextChapterErrorView(
        message: CoreTextEpubError.message(for: error),
        theme: theme,
        onUseWebView: { [weak viewModel] in viewModel?.useWebViewForSession() }
      )
      errorView.translatesAutoresizingMaskIntoConstraints = false
      errorView.onBackgroundClick = { [weak self] point in
        self?.handleTapZone(at: point, input: ReaderNavigationAction())
      }
      surfaceView.addSubview(errorView)
      NSLayoutConstraint.activate([
        errorView.leadingAnchor.constraint(equalTo: surfaceView.leadingAnchor),
        errorView.trailingAnchor.constraint(equalTo: surfaceView.trailingAnchor),
        errorView.topAnchor.constraint(equalTo: surfaceView.topAnchor),
        errorView.bottomAnchor.constraint(equalTo: surfaceView.bottomAnchor),
      ])
      self.errorView = errorView
      surfaceView.bindSelection(displayList: .empty, sourceText: "")
      commitPage(at: 0)
      showContent()
    }

    private func reloadChapter() {
      surfaceView.speechLanguage = viewModel.publicationLanguage
      surfaceView.cancelPendingTap()
      surfaceView.selectionController.clearSelection()
      layoutGeneration += 1
      let generation = layoutGeneration
      layoutTask?.cancel()
      layoutOperation?.cancel()
      layoutTask = nil
      layoutOperation = nil
      searchRange = nil
      sourceText = ""
      anchorOffsets = [:]
      chapterIsVertical = false
      displayLists = []
      linkRegions = []
      chapterLoadFailed = false
      surfaceView.displayList = nil
      surfaceView.searchRange = nil
      showLoading()

      let chapterIndex = max(
        0, min(viewModel.targetChapterIndex ?? viewModel.currentChapterIndex, viewModel.chapterCount - 1))
      if chapterIndex != currentChapterIndex || viewModel.navigationRequest != nil {
        placeOffset = nil
      }
      navigationID = viewModel.navigationID
      currentChapterIndex = chapterIndex
      currentPageIndex = max(0, viewModel.targetPageIndex ?? viewModel.currentPageIndex)

      guard let chapterURL = viewModel.chapterURL(at: chapterIndex), let rootURL = viewModel.resourceRootURL else {
        if viewModel.isLoading || !viewModel.hasContent {
          showLoading()
        } else {
          showChapterError(AppErrorType.missingRequiredData(message: "Missing EPUB chapter resources."))
        }
        return
      }

      layoutTask = Task { [weak self] in
        guard let self else { return }
        do {
          let measuredSize = self.surfaceView.bounds.size
          let viewportSize =
            measuredSize.width > 0 && measuredSize.height > 0
            ? measuredSize
            : self.viewModel.resolvedViewportSize ?? self.view.bounds.size
          let operation = CoreTextEpubLayoutOperation(
            rootURL: rootURL,
            chapterURL: chapterURL,
            preferences: self.preferences,
            theme: self.theme,
            flowStyle: .paged,
            viewportSize: viewportSize,
            publicationLanguage: self.viewModel.publicationLanguage,
            publicationReadingProgression: self.viewModel.publicationReadingProgression,
            generation: generation
          )
          self.layoutOperation = operation
          let chapter = try await operation.makePagedChapter(spineIndex: chapterIndex)
          guard generation == self.layoutGeneration else { return }
          guard !chapter.pages.isEmpty else { throw AppErrorType.noRenderablePages }
          self.sourceText = chapter.sourceText
          self.anchorOffsets = chapter.anchorOffsets
          self.chapterIsVertical = chapter.writingMode == .verticalRTL
          self.displayLists = chapter.pages
          self.linkRegions = chapter.linkRegions
          self.layoutTask = nil
          self.layoutOperation = nil
          self.viewModel.updateChapterPageCount(chapter.pages.count, for: chapterIndex)
          self.installInitialPage()
        } catch {
          guard generation == self.layoutGeneration else { return }
          if case HTMLLayoutError.cancelled = error { return }
          if error is CancellationError { return }
          self.layoutTask = nil
          self.layoutOperation = nil
          self.showChapterError(error)
        }
      }
    }

    private func resolvePendingAnchor() -> (page: Int, anchor: EpubContentAnchor, found: Bool)? {
      guard let anchor = viewModel.pendingAnchorNavigation(for: currentChapterIndex)?.anchor else { return nil }
      guard let range = CoreTextEpubAnchorResolver.range(for: anchor, sourceText: sourceText, anchors: anchorOffsets)
      else {
        searchRange = nil
        return (0, anchor, false)
      }
      if case .text = anchor { searchRange = range } else { searchRange = nil }
      let page = CoreTextEpubAnchorResolver.page(for: range, in: displayLists)
      return (page ?? 0, anchor, page != nil)
    }

    private func installInitialPage() {
      // A newer same-chapter request may have arrived while layout ran off the main thread.
      if (viewModel.targetChapterIndex ?? currentChapterIndex) == currentChapterIndex {
        navigationID = viewModel.navigationID
      }
      let pageCount = displayLists.count
      let requestedPage: Int
      if viewModel.targetPageIndex == -1 {
        requestedPage = pageCount - 1
      } else if let progression = viewModel.requestedProgression(for: currentChapterIndex) {
        requestedPage = Int(floor(Double(pageCount) * progression))
      } else if let targetPage = viewModel.targetPageIndex {
        requestedPage = targetPage
      } else if let placeOffset,
        let page = CoreTextEpubAnchorResolver.page(drawing: placeOffset, in: displayLists)
      {
        requestedPage = page
      } else {
        requestedPage = currentPageIndex
      }
      if let resolved = resolvePendingAnchor() {
        presentPage(at: resolved.page, animated: false)
        commitPage(at: resolved.page, resolvedAnchor: resolved.anchor, anchorWasFound: resolved.found)
      } else {
        let pageIndex = max(0, min(pageCount - 1, requestedPage))
        presentPage(at: pageIndex, animated: false)
        commitPage(at: pageIndex)
      }
      showContent()
    }

    private func navigateToTargetIfNeeded() {
      let targetChapter = viewModel.targetChapterIndex ?? currentChapterIndex
      if targetChapter != currentChapterIndex {
        reloadChapter()
        return
      }
      guard isContentReady else { return }
      if viewModel.targetChapterIndex == currentChapterIndex { navigationID = viewModel.navigationID }
      if chapterLoadFailed {
        commitPage(at: 0)
        return
      }
      guard !displayLists.isEmpty, let targetPage = viewModel.targetPageIndex else { return }
      if let resolved = resolvePendingAnchor() {
        presentPage(at: resolved.page, animated: false)
        commitPage(at: resolved.page, resolvedAnchor: resolved.anchor, anchorWasFound: resolved.found)
        return
      }
      searchRange = nil
      surfaceView.searchRange = nil
      let pageIndex = targetPage < 0 ? displayLists.count - 1 : max(0, min(targetPage, displayLists.count - 1))
      if pageIndex != currentPageIndex {
        presentPage(at: pageIndex, animated: animatePageTransitions)
      }
      commitPage(at: pageIndex)
    }

    private func presentPage(at pageIndex: Int, animated: Bool) {
      guard displayLists.indices.contains(pageIndex) else { return }
      surfaceView.cancelPendingTap()
      let previousPage = currentPageIndex
      if animated, previousPage != pageIndex, !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
        let transition = CATransition()
        transition.duration = 0.22
        transition.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
        transition.type = .push
        let movesForward = pageIndex > previousPage
        let entersFromRight = movesForward != paginationLayout.usesReverseScrollLeft
        transition.subtype = entersFromRight ? .fromRight : .fromLeft
        surfaceView.layer?.add(transition, forKey: "pageTurn")
      }
      surfaceView.displayList = displayLists[pageIndex]
      surfaceView.searchRange = searchRange
      surfaceView.bindSelection(displayList: displayLists[pageIndex], sourceText: sourceText)
      surfaceView.displayIfNeeded()
    }

    private func commitPage(
      at pageIndex: Int, origin: EpubPositionOrigin = .layout,
      resolvedAnchor: EpubContentAnchor? = nil,
      anchorWasFound: Bool = true
    ) {
      guard navigationID == viewModel.navigationID else { return }
      if pageIndex != currentPageIndex {
        surfaceView.selectionController.clearSelection()
      }
      currentPageIndex = pageIndex
      updatePlaceOffset()
      updateOverlayLabels()
      viewModel.receiveLanding(
        EpubPageLanding(
          chapterIndex: currentChapterIndex,
          pageIndex: pageIndex,
          layout: chapterLoadFailed ? .failed : .content(pageCount: max(1, displayLists.count)),
          navigationID: navigationID,
          origin: origin, anchorWasFound: anchorWasFound,
          resolvedAnchor: resolvedAnchor
        )
      )
    }

    private func updatePlaceOffset() {
      guard displayLists.indices.contains(currentPageIndex) else { return }
      placeOffset = CoreTextEpubAnchorResolver.placeOffset(
        keeping: placeOffset, on: displayLists[currentPageIndex])
    }

    // MARK: - Input

    private func handleLinkClick(at point: CGPoint, input: ReaderNavigationAction) -> Bool {
      guard isContentReady, !chapterLoadFailed,
        linkRegions.indices.contains(currentPageIndex),
        let region = linkRegions[currentPageIndex].hitTest(point),
        let chapterURL = viewModel.chapterURL(at: currentChapterIndex),
        let url = URL(string: region.href, relativeTo: chapterURL)
      else { return false }
      viewModel.followLink(EpubLinkActivation(url: url, input: input))
      return true
    }

    private func handleTapZone(at point: CGPoint, input: ReaderNavigationAction) {
      guard isContentReady else { return }
      let size = surfaceView.bounds.size
      guard size.width > 0, size.height > 0 else { return }
      let action = TapZoneHelper.action(
        normalizedX: point.x / size.width,
        normalizedY: point.y / size.height,
        tapZoneMode: AppConfig.epubTapZoneMode,
        tapZoneInversionMode: AppConfig.epubTapZoneInversionMode,
        readingDirection: paginationLayout.reversesHorizontalGestureDirection ? .rtl : .ltr
      )
      switch action {
      case .previous:
        navigateStep(offset: -1, input: input)
      case .next:
        navigateStep(offset: 1, input: input)
      case .toggleControls:
        onCenterTap()
      }
    }

    private func handleHorizontalSwipe(deltaX: CGFloat, input: ReaderNavigationAction) {
      guard isContentReady else { return }
      // Physical finger movement (independent of natural scrolling): negative = leftward.
      let isForward = paginationLayout.reversesHorizontalGestureDirection ? deltaX > 0 : deltaX < 0
      navigateStep(offset: isForward ? 1 : -1, input: input)
    }

    private func navigateStep(offset: Int, input: ReaderNavigationAction) {
      let target = currentPageIndex + offset
      if displayLists.indices.contains(target) {
        presentPage(at: target, animated: animatePageTransitions)
        commitPage(at: target, origin: .navigation(input))
        return
      }
      let targetChapter = currentChapterIndex + offset
      if viewModel.chapterCount > targetChapter, targetChapter >= 0 {
        viewModel.navigateToPage(
          chapterIndex: targetChapter, pageIndex: offset > 0 ? 0 : -1, input: input)
      } else if offset > 0 {
        onEndReached(input)
      }
    }
  }
#endif
