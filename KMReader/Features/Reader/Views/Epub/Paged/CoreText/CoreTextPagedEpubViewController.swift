#if os(iOS)
  import SwiftUI
  import UIKit
  import YueduCoreText

  @MainActor
  final class CoreTextPagedEpubViewController: UIViewController, UIPageViewControllerDataSource,
    UIPageViewControllerDelegate, UIGestureRecognizerDelegate
  {
    private let viewModel: EpubReaderViewModel
    private var preferences: EpubThemePreferences
    private var colorScheme: ColorScheme
    private var animatePageTransitions: Bool
    private var onEndReached: (ReaderNavigationAction) -> Void
    private var tapZoneMode: TapZoneMode
    private var tapZoneInversionMode: TapZoneInversionMode

    private var pageViewController: UIPageViewController!
    private var loadingIndicator: UIActivityIndicatorView?
    private var tapRecognizer: UITapGestureRecognizer?
    private var longPressRecognizer: UILongPressGestureRecognizer?
    private var chapterBoundaryPanRecognizer: UIPanGestureRecognizer?
    private var activeChapterBoundaryStep: (step: Int, input: ReaderNavigationAction)?
    private let selectionController = CoreTextTextSelectionController()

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
    private var pendingPageCommitIndex: Int?
    /// Source character that marks the reader's place in the current chapter,
    /// kept across relayouts until the reader moves to another page.
    private var placeOffset: Int?
    private var isContentReady = false
    private var lastLayoutSize: CGSize = .zero
    private var runningLabelsView: EpubRunningLabelsView?
    private var containerConstraints:
      (
        top: NSLayoutConstraint, leading: NSLayoutConstraint,
        trailing: NSLayoutConstraint, bottom: NSLayoutConstraint
      )?

    init(
      viewModel: EpubReaderViewModel,
      preferences: EpubThemePreferences,
      colorScheme: ColorScheme,
      animatePageTransitions: Bool,
      onEndReached: @escaping (ReaderNavigationAction) -> Void,
      tapZoneMode: TapZoneMode,
      tapZoneInversionMode: TapZoneInversionMode
    ) {
      self.viewModel = viewModel
      self.preferences = preferences
      self.colorScheme = colorScheme
      self.animatePageTransitions = animatePageTransitions
      self.onEndReached = onEndReached
      self.tapZoneMode = tapZoneMode
      self.tapZoneInversionMode = tapZoneInversionMode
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
      chapterLoadFailed ? 1 : displayLists.count
    }

    override func viewDidLoad() {
      super.viewDidLoad()
      selectionController.translationPresenter = viewModel.translationPresenter
      selectionController.translationAnchorView = view
      selectionController.speechLanguage = viewModel.publicationLanguage
      view.backgroundColor = theme.uiColorBackground
      selectionController.onActiveChange = { [weak self] active in
        if active { self?.viewModel.setControlsVisible(false) }
      }
      setupPageViewController()
      setupGestures()
      showLoading()
    }

    override func viewDidDisappear(_ animated: Bool) {
      super.viewDidDisappear(animated)
      if view.window == nil { selectionController.clearSelection() }
    }

    override func viewDidLayoutSubviews() {
      super.viewDidLayoutSubviews()
      let size = pageViewController.view.bounds.size
      guard size.width > 0, size.height > 0 else { return }
      viewModel.updateViewport(size: view.bounds.size)
      guard size != lastLayoutSize else { return }
      lastLayoutSize = size
      reloadChapter()
    }

    func configure(
      preferences: EpubThemePreferences,
      colorScheme: ColorScheme,
      animatePageTransitions: Bool,
      onEndReached: @escaping (ReaderNavigationAction) -> Void,
      tapZoneMode: TapZoneMode,
      tapZoneInversionMode: TapZoneInversionMode
    ) {
      let layoutAppearanceChanged =
        preferences != self.preferences
        || colorScheme != self.colorScheme

      self.preferences = preferences
      self.colorScheme = colorScheme
      self.animatePageTransitions = animatePageTransitions
      self.onEndReached = onEndReached
      self.tapZoneMode = tapZoneMode
      self.tapZoneInversionMode = tapZoneInversionMode

      view.backgroundColor = theme.uiColorBackground
      applyContainerInsets()
      refreshRunningLabels()

      let shouldLoadContent =
        !isContentReady && layoutTask == nil && !viewModel.isLoading && viewModel.hasContent
        && viewModel.errorMessage == nil
      if layoutAppearanceChanged || shouldLoadContent {
        reloadChapter()
      } else {
        navigateToTargetIfNeeded()
      }
    }

    // Vertical safe areas are reserved by the chrome heights in containerInsets;
    // useSafeArea only governs horizontal notch avoidance on iPhone.
    private var topAnchor: NSLayoutYAxisAnchor {
      view.topAnchor
    }

    private var bottomAnchor: NSLayoutYAxisAnchor {
      view.bottomAnchor
    }

    private var leadingAnchor: NSLayoutXAxisAnchor {
      viewModel.useSafeArea ? view.safeAreaLayoutGuide.leadingAnchor : view.leadingAnchor
    }

    private var trailingAnchor: NSLayoutXAxisAnchor {
      viewModel.useSafeArea ? view.safeAreaLayoutGuide.trailingAnchor : view.trailingAnchor
    }

    private func setupPageViewController() {
      pageViewController = UIPageViewController(
        transitionStyle: .scroll,
        navigationOrientation: .horizontal,
        options: nil
      )
      pageViewController.dataSource = self
      pageViewController.delegate = self
      addChild(pageViewController)
      view.addSubview(pageViewController.view)
      pageViewController.view.translatesAutoresizingMaskIntoConstraints = false
      let containerInsets = viewModel.containerInsetsForLabels().uiEdgeInsets
      let top = pageViewController.view.topAnchor.constraint(equalTo: topAnchor, constant: containerInsets.top)
      let leading = pageViewController.view.leadingAnchor.constraint(
        equalTo: leadingAnchor, constant: containerInsets.left)
      let trailing = trailingAnchor.constraint(
        equalTo: pageViewController.view.trailingAnchor, constant: containerInsets.right)
      let bottom = bottomAnchor.constraint(
        equalTo: pageViewController.view.bottomAnchor, constant: containerInsets.bottom)
      containerConstraints = (top, leading, trailing, bottom)
      NSLayoutConstraint.activate([top, leading, trailing, bottom])
      pageViewController.didMove(toParent: self)

      runningLabelsView = EpubRunningLabelsView.install(in: view, container: pageViewController.view)
      refreshRunningLabels()

      let indicator = UIActivityIndicatorView(style: .medium)
      indicator.hidesWhenStopped = true
      indicator.color = theme.uiColorText
      indicator.translatesAutoresizingMaskIntoConstraints = false
      view.addSubview(indicator)
      NSLayoutConstraint.activate([
        indicator.centerXAnchor.constraint(equalTo: view.centerXAnchor),
        indicator.centerYAnchor.constraint(equalTo: view.centerYAnchor),
      ])
      loadingIndicator = indicator
    }

    private func applyContainerInsets() {
      guard let containerConstraints, isViewLoaded else { return }
      let insets = viewModel.containerInsetsForLabels().uiEdgeInsets
      containerConstraints.top.constant = insets.top
      containerConstraints.leading.constant = insets.left
      containerConstraints.trailing.constant = insets.right
      containerConstraints.bottom.constant = insets.bottom
      view.layoutIfNeeded()
    }

    private func setupGestures() {
      let tapRecognizer = ReaderTapGestureRecognizer(target: self, action: #selector(handleTap(_:)))
      tapRecognizer.delegate = self
      tapRecognizer.cancelsTouchesInView = false
      let longPressRecognizer = UILongPressGestureRecognizer(target: self, action: #selector(handleLongPress(_:)))
      longPressRecognizer.delegate = self
      longPressRecognizer.cancelsTouchesInView = true
      if let scrollView = pageViewController.view.subviews.compactMap({ $0 as? UIScrollView }).first {
        scrollView.panGestureRecognizer.addTarget(self, action: #selector(handlePageScrollPan(_:)))
        tapRecognizer.require(toFail: scrollView.panGestureRecognizer)
        scrollView.panGestureRecognizer.require(toFail: longPressRecognizer)
        for handlePan in selectionController.handlePanRecognizers {
          scrollView.panGestureRecognizer.require(toFail: handlePan)
        }
      }
      // UIPageViewController does not reliably report boundary drags when no
      // sibling page exists, so chapter turns need their own recognizer.
      let chapterPanRecognizer = UIPanGestureRecognizer(
        target: self, action: #selector(handleChapterBoundaryPan(_:)))
      chapterPanRecognizer.delegate = self
      chapterPanRecognizer.cancelsTouchesInView = false
      chapterPanRecognizer.maximumNumberOfTouches = 1
      chapterPanRecognizer.require(toFail: longPressRecognizer)
      tapRecognizer.require(toFail: chapterPanRecognizer)
      for handlePan in selectionController.handlePanRecognizers {
        chapterPanRecognizer.require(toFail: handlePan)
      }
      view.addGestureRecognizer(chapterPanRecognizer)
      self.chapterBoundaryPanRecognizer = chapterPanRecognizer

      tapRecognizer.require(toFail: longPressRecognizer)
      view.addGestureRecognizer(longPressRecognizer)
      view.addGestureRecognizer(tapRecognizer)
      self.tapRecognizer = tapRecognizer
      self.longPressRecognizer = longPressRecognizer
    }

    private func imageTarget(at point: CGPoint) -> EpubImageTarget? {
      guard isContentReady, !chapterLoadFailed,
        let visiblePage = pageViewController.viewControllers?.first as? CoreTextPageViewController,
        visiblePage.layoutGeneration == layoutGeneration,
        displayLists.indices.contains(visiblePage.pageIndex),
        let chapterURL = viewModel.chapterURL(at: currentChapterIndex),
        let rootURL = viewModel.resourceRootURL
      else { return nil }
      return CoreTextImageHitTest.target(
        in: displayLists[visiblePage.pageIndex],
        at: point,
        chapterIndex: currentChapterIndex,
        chapterURL: chapterURL,
        rootURL: rootURL
      )
    }

    private func refreshRunningLabels() {
      runningLabelsView?.apply(
        viewModel.runningLabels(
          chapterIndex: currentChapterIndex,
          pageIndex: currentPageIndex,
          pageCount: displayedPageCount,
          isContent: isContentReady && !chapterLoadFailed
        )
      )
    }

    private func showLoading() {
      isContentReady = false
      pageViewController.view.alpha = 0.05
      loadingIndicator?.startAnimating()
      refreshRunningLabels()
    }

    private func showChapterError(_ error: Error) {
      let message = CoreTextEpubError.message(for: error)
      selectionController.clearSelection()
      chapterLoadFailed = true
      searchRange = nil
      sourceText = ""
      anchorOffsets = [:]
      displayLists = []
      linkRegions = []
      viewModel.markChapterLoadFailed(currentChapterIndex)
      refreshRunningLabels()
      pageViewController.dataSource = self
      let controller = CoreTextErrorPageViewController(
        message: message, theme: theme,
        onUseWebView: { [weak viewModel] in viewModel?.useWebViewForSession() })
      pageViewController.setViewControllers([controller], direction: .forward, animated: false)
      commitPage(at: 0)
      showContent()
    }

    private func showContent() {
      isContentReady = true
      loadingIndicator?.stopAnimating()
      pageViewController.view.alpha = 1
      refreshRunningLabels()
      bindSelectionToCurrentPage()
    }

    private func reloadChapter() {
      selectionController.speechLanguage = viewModel.publicationLanguage
      selectionController.clearSelection()
      activeChapterBoundaryStep = nil
      pendingPageCommitIndex = nil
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
      pageViewController.dataSource = nil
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
          let measuredViewportSize = self.pageViewController.view.bounds.size
          let viewportSize =
            measuredViewportSize.width > 0 && measuredViewportSize.height > 0
            ? measuredViewportSize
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
          guard !chapter.pages.isEmpty else {
            throw AppErrorType.noRenderablePages
          }
          self.sourceText = chapter.sourceText
          self.anchorOffsets = chapter.anchorOffsets
          self.chapterIsVertical = chapter.writingMode == .verticalRTL
          self.displayLists = chapter.pages
          self.linkRegions = chapter.linkRegions
          self.layoutOperation = nil
          self.viewModel.updateChapterPageCount(chapter.pages.count, for: chapterIndex)
          self.installInitialPage()
        } catch {
          guard generation == self.layoutGeneration else { return }
          if case HTMLLayoutError.cancelled = error { return }
          if error is CancellationError { return }
          self.showChapterError(error)
        }
      }
    }

    private func resolvePendingAnchor() -> Int? {
      guard let anchor = viewModel.pendingAnchorNavigation(for: currentChapterIndex)?.anchor else { return nil }
      guard let range = CoreTextEpubAnchorResolver.range(for: anchor, sourceText: sourceText, anchors: anchorOffsets)
      else {
        searchRange = nil
        return 0
      }
      if case .text = anchor { searchRange = range } else { searchRange = nil }
      return CoreTextEpubAnchorResolver.page(for: range, in: displayLists) ?? 0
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
      let pageIndex = resolvePendingAnchor() ?? max(0, min(pageCount - 1, requestedPage))
      currentPageIndex = pageIndex
      guard let controller = makePageController(at: pageIndex) else {
        showChapterError(AppErrorType.noRenderablePages)
        return
      }
      pageViewController.dataSource = self
      pageViewController.setViewControllers([controller], direction: .forward, animated: false)
      commitPage(at: pageIndex)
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
      let anchor = viewModel.pendingAnchorNavigation(for: currentChapterIndex)
      let pageIndex =
        resolvePendingAnchor()
        ?? (targetPage < 0 ? displayLists.count - 1 : max(0, min(targetPage, displayLists.count - 1)))
      if pageIndex != currentPageIndex || anchor != nil {
        showPage(at: pageIndex, animated: anchor == nil && animatePageTransitions, origin: .layout)
      } else {
        commitPage(at: pageIndex)
      }
    }

    private func showPage(at pageIndex: Int, animated: Bool, origin: EpubPositionOrigin) {
      guard let controller = makePageController(at: pageIndex) else { return }
      let direction: UIPageViewController.NavigationDirection
      if pageIndex > currentPageIndex {
        direction = paginationLayout.usesReverseScrollLeft ? .reverse : .forward
      } else {
        direction = paginationLayout.usesReverseScrollLeft ? .forward : .reverse
      }
      pendingPageCommitIndex = pageIndex
      let requestID = navigationID
      pageViewController.setViewControllers(
        [controller],
        direction: direction,
        animated: animated
      ) { [weak self] completed in
        guard let self, navigationID == requestID, viewModel.navigationID == requestID else { return }
        guard completed else {
          if pendingPageCommitIndex == pageIndex { pendingPageCommitIndex = nil }
          return
        }
        commitPage(at: pageIndex, origin: origin)
      }
    }

    private func commitPage(at pageIndex: Int, origin: EpubPositionOrigin = .layout) {
      guard navigationID == viewModel.navigationID else { return }
      pendingPageCommitIndex = nil
      if pageIndex != currentPageIndex {
        selectionController.clearSelection()
      }
      currentPageIndex = pageIndex
      updatePlaceOffset()
      refreshRunningLabels()
      bindSelectionToCurrentPage()
      let pendingAnchor = viewModel.pendingAnchorNavigation(for: currentChapterIndex)?.anchor
      let resolvedPage = pendingAnchor.flatMap { anchor -> Int? in
        guard
          let range = CoreTextEpubAnchorResolver.range(for: anchor, sourceText: sourceText, anchors: anchorOffsets)
        else { return nil }
        return CoreTextEpubAnchorResolver.page(for: range, in: displayLists)
      }
      let resolvedAnchor = pageIndex == (resolvedPage ?? 0) ? pendingAnchor : nil
      viewModel.receiveLanding(
        EpubPageLanding(
          chapterIndex: currentChapterIndex, pageIndex: pageIndex,
          layout: chapterLoadFailed ? .failed : .content(pageCount: max(1, displayLists.count)),
          navigationID: navigationID,
          origin: origin, anchorWasFound: pendingAnchor == nil || resolvedPage != nil,
          resolvedAnchor: resolvedAnchor
        ))
    }

    private func updatePlaceOffset() {
      guard displayLists.indices.contains(currentPageIndex) else { return }
      placeOffset = CoreTextEpubAnchorResolver.placeOffset(
        keeping: placeOffset, on: displayLists[currentPageIndex])
    }

    private func bindSelectionToCurrentPage() {
      guard !chapterLoadFailed,
        let pageController = pageViewController.viewControllers?.first as? CoreTextPageViewController,
        pageController.layoutGeneration == layoutGeneration,
        displayLists.indices.contains(pageController.pageIndex),
        let displayView = pageController.view as? CoreTextDisplayListView
      else { return }
      selectionController.bind(
        contentView: displayView,
        displayList: displayLists[pageController.pageIndex],
        sourceText: sourceText
      )
    }

    private func makePageController(at pageIndex: Int) -> CoreTextPageViewController? {
      guard displayLists.indices.contains(pageIndex), linkRegions.indices.contains(pageIndex) else { return nil }
      return CoreTextPageViewController(
        pageIndex: pageIndex,
        layoutGeneration: layoutGeneration,
        displayList: displayLists[pageIndex],
        linkRegions: linkRegions[pageIndex],
        theme: theme, searchRange: searchRange
      )
    }

    @objc private func handleTap(_ recognizer: ReaderTapGestureRecognizer) {
      guard let input = recognizer.tapInput else { return }
      guard isContentReady else { return }
      let location = recognizer.location(in: view)
      let contentLocation = recognizer.location(in: pageViewController.view)
      if selectionController.handleTap(at: contentLocation) { return }
      if linkRegions.indices.contains(currentPageIndex),
        let region = linkRegions[currentPageIndex].hitTest(contentLocation),
        let chapterURL = viewModel.chapterURL(at: currentChapterIndex),
        let url = URL(string: region.href, relativeTo: chapterURL)
      {
        viewModel.followLink(EpubLinkActivation(url: url, input: input))
        return
      }

      let size = view.bounds.size
      guard size.width > 0, size.height > 0 else { return }
      let action = TapZoneHelper.action(
        normalizedX: location.x / size.width,
        normalizedY: location.y / size.height,
        tapZoneMode: tapZoneMode,
        tapZoneInversionMode: tapZoneInversionMode,
        readingDirection: readingDirection
      )
      guard let step = viewModel.pageTurnStep(for: action) else { return }
      navigateStep(offset: step, input: input)
    }

    @objc private func handleLongPress(_ recognizer: UILongPressGestureRecognizer) {
      let point = recognizer.location(in: pageViewController.view)
      switch recognizer.state {
      case .began:
        if let target = imageTarget(at: point) {
          selectionController.clearSelection()
          HapticFeedback.light()
          viewModel.presentImageViewer(target)
        } else {
          selectionController.beginSelection(at: point)
        }
      case .changed:
        selectionController.updateLongPressSelection(at: point)
      case .ended, .cancelled, .failed:
        selectionController.endLongPressSelection()
      default:
        break
      }
    }

    private var readingDirection: ReadingDirection {
      // Paged CoreText always turns horizontally; align auto tap-zone inversion
      // with the chapter's actual turn direction (RTL, vertical, or TTB).
      paginationLayout.reversesHorizontalGestureDirection ? .rtl : .ltr
    }

    private func navigateStep(offset: Int, input: ReaderNavigationAction) {
      let target = currentPageIndex + offset
      if displayLists.indices.contains(target) {
        showPage(at: target, animated: animatePageTransitions, origin: .navigation(input))
        return
      }
      let targetChapter = currentChapterIndex + offset
      if viewModel.chapterCount > targetChapter, targetChapter >= 0 {
        viewModel.navigateToPage(chapterIndex: targetChapter, pageIndex: offset > 0 ? 0 : -1, input: input)
        reloadChapter()
      } else if offset > 0 {
        onEndReached(input)
      }
    }

    private var panOrigin: EpubPositionOrigin = .layout

    @objc private func handlePageScrollPan(_ recognizer: UIPanGestureRecognizer) {
      guard recognizer.state == .began else { return }
      panOrigin = .input
      selectionController.clearSelection()
      viewModel.setControlsVisible(false)
    }

    private func chapterBoundaryStep(for recognizer: UIPanGestureRecognizer) -> Int? {
      guard isContentReady, displayedPageCount > 0, pendingPageCommitIndex == nil else { return nil }
      let velocityX = recognizer.velocity(in: view).x
      let directionSignal = velocityX != 0 ? velocityX : recognizer.translation(in: view).x
      guard directionSignal != 0 else { return nil }
      let isForward = paginationLayout.reversesHorizontalGestureDirection ? directionSignal > 0 : directionSignal < 0
      if isForward, currentPageIndex == displayedPageCount - 1 { return 1 }
      if !isForward, currentPageIndex == 0, currentChapterIndex > 0 { return -1 }
      return nil
    }

    @objc private func handleChapterBoundaryPan(_ recognizer: UIPanGestureRecognizer) {
      switch recognizer.state {
      case .began:
        let step = chapterBoundaryStep(for: recognizer)
        activeChapterBoundaryStep = step.map { ($0, ReaderNavigationAction()) }
        guard step != nil else { return }
        selectionController.clearSelection()
        viewModel.setControlsVisible(false)
      case .ended:
        let movement = activeChapterBoundaryStep
        activeChapterBoundaryStep = nil
        guard isContentReady, pendingPageCommitIndex == nil, let (step, input) = movement else { return }
        let translationX = recognizer.translation(in: view).x
        let velocityX = recognizer.velocity(in: view).x
        let logicalTranslation = paginationLayout.reversesHorizontalGestureDirection ? translationX : -translationX
        let logicalVelocity = paginationLayout.reversesHorizontalGestureDirection ? velocityX : -velocityX
        let distance = logicalTranslation * CGFloat(step)
        let velocity = logicalVelocity * CGFloat(step)
        guard distance >= 80 || velocity >= 450 else { return }
        navigateStep(offset: step, input: input)
      case .cancelled, .failed:
        activeChapterBoundaryStep = nil
      default:
        break
      }
    }

    func pageViewController(
      _ pageViewController: UIPageViewController,
      viewControllerBefore viewController: UIViewController
    ) -> UIViewController? {
      // In right-to-left and vertical chapters the next page sits to the left,
      // so UIPageViewController's "before" (swipe right) advances and "after"
      // (swipe left) goes back — matching `showPage` and the boundary pan.
      adjacentPageController(
        for: viewController,
        delta: paginationLayout.reversesHorizontalGestureDirection ? 1 : -1
      )
    }

    func pageViewController(
      _ pageViewController: UIPageViewController,
      viewControllerAfter viewController: UIViewController
    ) -> UIViewController? {
      adjacentPageController(
        for: viewController,
        delta: paginationLayout.reversesHorizontalGestureDirection ? -1 : 1
      )
    }

    private func adjacentPageController(for viewController: UIViewController, delta: Int) -> UIViewController? {
      guard let pageController = viewController as? CoreTextPageViewController,
        pageController.layoutGeneration == layoutGeneration
      else {
        return nil
      }
      return makePageController(at: pageController.pageIndex + delta)
    }

    func pageViewController(
      _ pageViewController: UIPageViewController,
      didFinishAnimating finished: Bool,
      previousViewControllers: [UIViewController],
      transitionCompleted completed: Bool
    ) {
      guard finished,
        let pageController = pageViewController.viewControllers?.first as? CoreTextPageViewController,
        pageController.layoutGeneration == layoutGeneration
      else {
        return
      }
      guard completed else {
        if pageController.pageIndex == currentPageIndex {
          pendingPageCommitIndex = nil
        }
        return
      }
      guard pendingPageCommitIndex != pageController.pageIndex else { return }
      commitPage(at: pageController.pageIndex, origin: panOrigin)
    }

    func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
      if selectionController.isGestureActive { return false }
      if let chapterPanRecognizer = chapterBoundaryPanRecognizer, gestureRecognizer === chapterPanRecognizer {
        let velocity = chapterPanRecognizer.velocity(in: view)
        guard abs(velocity.x) > abs(velocity.y) else { return false }
        return chapterBoundaryStep(for: chapterPanRecognizer) != nil
      }
      guard gestureRecognizer === longPressRecognizer else { return true }
      let point = gestureRecognizer.location(in: pageViewController.view)
      if imageTarget(at: point) != nil { return true }
      return selectionController.canBeginSelection(at: point)
    }

    func gestureRecognizer(
      _ gestureRecognizer: UIGestureRecognizer,
      shouldRecognizeSimultaneouslyWith otherGestureRecognizer: UIGestureRecognizer
    ) -> Bool {
      if isSelectionPan(gestureRecognizer) || isSelectionPan(otherGestureRecognizer) {
        return false
      }
      return !selectionController.isLongPressSelecting
    }

    private func isSelectionPan(_ recognizer: UIGestureRecognizer) -> Bool {
      selectionController.handlePanRecognizers.contains { $0 === recognizer }
    }

    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
      if gestureRecognizer === tapRecognizer {
        selectionController.noteTouchBegan(at: touch.location(in: pageViewController.view))
      }
      // The scroll view's pan already requires the handle pans to fail; keep
      // the long-press and chapter-boundary recognizers off handle touches too.
      if gestureRecognizer !== tapRecognizer, touch.view is CoreTextSelectionHandleView {
        return false
      }
      return true
    }
  }
#endif
