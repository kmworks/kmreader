#if os(macOS)
  import AppKit
  import SwiftUI
  import YueduCoreText
  import YueduCoreTextTypography

  /// macOS CoreText EPUB scrolled host: incremental `BrowserViewportLayoutOwner`
  /// layout for horizontal chapters (source-offset virtual pagination) and
  /// continuous horizontal-axis scrolling for vertical-rl chapters.
  @MainActor
  final class CoreTextScrolledEpubViewController_macOS: NSViewController {
    private let viewModel: EpubReaderViewModel
    private var preferences: EpubThemePreferences
    private var colorScheme: ColorScheme
    private var tapScrollPercentage: Double
    private var animateTapTurns: Bool
    private var overlayPreferences: EpubOverlayPreferences
    private var showingControls: Bool
    private var bookTitle: String?
    private var onCenterTap: () -> Void
    private var onEndReached: (ReaderNavigationAction) -> Void

    private var scrollView: NSScrollView!
    private let documentView = CoreTextContinuousDocumentView_macOS()
    private var loadingIndicator: NSProgressIndicator?
    private var errorView: CoreTextChapterErrorView?
    private var infoOverlay: WebPubInfoOverlaySupport.AppKitOverlay?
    private var scrollConstraints:
      (
        top: NSLayoutConstraint, leading: NSLayoutConstraint,
        trailing: NSLayoutConstraint, bottom: NSLayoutConstraint
      )?

    private var document: BrowserScrollDocument?
    private var linkRegions: LinkInteractionRegionSet?
    private var layoutTask: Task<Void, Never>?
    private var layoutOperation: CoreTextEpubLayoutOperation?
    private var viewportOwner: BrowserViewportLayoutOwner?
    private var viewportSnapshot: BrowserViewportSnapshot?
    private var viewportPagination: CoreTextViewportPagination?
    private var viewportTask: Task<Void, Never>?
    private var viewportTaskToken = 0
    private var materializingNavigationID: UUID?
    private var tapTurnAnimationToken = 0
    private var isAnimatingTapTurn = false
    private var pendingViewportSnapshot:
      (snapshot: BrowserViewportSnapshot, anchorOffset: Int, previousAnchorY: CGFloat)?
    private let scrollInput = ReaderScrollInput()
    private var preservedSourceOffset: Int?
    private var initialViewportLanding: (sourceOffset: Int, isLastPage: Bool)?
    private var continuousWritingMode: ReaderWritingMode = .horizontal
    private var layoutGeneration = 0
    private var navigationID = UUID()
    private var currentChapterIndex: Int
    private var currentPageIndex: Int
    private var restoreProgression: Double?
    private var isContentReady = false
    private var lastLayoutSize: CGSize = .zero

    init(
      viewModel: EpubReaderViewModel,
      preferences: EpubThemePreferences,
      colorScheme: ColorScheme,
      tapScrollPercentage: Double,
      animateTapTurns: Bool,
      overlayPreferences: EpubOverlayPreferences,
      showingControls: Bool,
      bookTitle: String?,
      onCenterTap: @escaping () -> Void,
      onEndReached: @escaping (ReaderNavigationAction) -> Void
    ) {
      self.viewModel = viewModel
      self.preferences = preferences
      self.colorScheme = colorScheme
      self.tapScrollPercentage = tapScrollPercentage
      self.animateTapTurns = animateTapTurns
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
      viewportTask?.cancel()
      NotificationCenter.default.removeObserver(self)
    }

    private var theme: ReaderTheme {
      preferences.resolvedTheme(for: colorScheme)
    }

    private var viewportSize: CGSize {
      scrollView?.contentSize ?? .zero
    }

    private var isHorizontalScrollAxis: Bool {
      viewportOwner == nil && continuousWritingMode == .verticalRTL
    }

    private var scrollExtent: CGFloat {
      max(1, isHorizontalScrollAxis ? viewportSize.width : viewportSize.height)
    }

    private var contentExtent: CGFloat {
      guard let document else { return 0 }
      return isHorizontalScrollAxis ? max(document.contentSize.width, viewportSize.width) : document.contentSize.height
    }

    private var maximumOffset: CGFloat {
      max(0, contentExtent - scrollExtent)
    }

    private var currentScrollOffset: CGFloat {
      let origin = scrollView.contentView.bounds.origin
      return isHorizontalScrollAxis ? origin.x : origin.y
    }

    private var scrollPagination: EpubScrollPagination {
      EpubScrollPagination(contentHeight: contentExtent, viewportHeight: scrollExtent)
    }

    private var currentPageCount: Int {
      viewportPagination?.pageCount ?? scrollPagination.pageCount
    }

    override func loadView() {
      let rootView = NSView(frame: .zero)
      rootView.wantsLayer = true
      view = rootView
    }

    override func viewDidLoad() {
      super.viewDidLoad()
      view.layer?.backgroundColor = theme.platformBackgroundColor.cgColor

      scrollView = NSScrollView(frame: .zero)
      scrollView.drawsBackground = false
      scrollView.automaticallyAdjustsContentInsets = false
      scrollView.hasVerticalScroller = true
      scrollView.hasHorizontalScroller = false
      scrollView.autohidesScrollers = true
      scrollView.scrollerStyle = .overlay
      scrollView.contentView.postsBoundsChangedNotifications = true
      scrollView.translatesAutoresizingMaskIntoConstraints = false
      scrollView.documentView = documentView
      view.addSubview(scrollView)

      let insets = viewModel.containerInsetsForLabels()
      let top = scrollView.topAnchor.constraint(equalTo: view.topAnchor, constant: insets.top)
      let leading = scrollView.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: insets.left)
      let trailing = view.trailingAnchor.constraint(equalTo: scrollView.trailingAnchor, constant: insets.right)
      let bottom = view.bottomAnchor.constraint(equalTo: scrollView.bottomAnchor, constant: insets.bottom)
      scrollConstraints = (top, leading, trailing, bottom)
      NSLayoutConstraint.activate([top, leading, trailing, bottom])

      documentView.onLinkClick = { [weak self] point, input in self?.handleLinkClick(at: point, input: input) ?? false }
      documentView.onTapZone = { [weak self] point, input in self?.handleTapZone(at: point, input: input) }
      documentView.onDidEndLiveResize = { [weak self] in self?.reloadIfSizeChanged() }
      documentView.translationPresenter = viewModel.translationPresenter
      documentView.translationAnchorView = view
      documentView.speechLanguage = viewModel.publicationLanguage

      NotificationCenter.default.addObserver(
        self,
        selector: #selector(clipViewBoundsDidChange),
        name: NSView.boundsDidChangeNotification,
        object: scrollView.contentView
      )
      scrollInput.onMove = { [weak self] input in
        guard let self, isContentReady else { return }
        updatePageFromScroll(origin: .navigation(input))
      }
      scrollInput.onEnd = { [weak self] _, _ in self?.requestViewportLayoutIfNeeded() }
      scrollInput.observe(scrollView)

      infoOverlay = WebPubInfoOverlaySupport.AppKitOverlay(
        containerView: view,
        topOffset: viewModel.labelTopOffset,
        bottomOffset: viewModel.labelBottomOffset,
        theme: theme
      )

      let indicator = NSProgressIndicator()
      indicator.style = .spinning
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
      // Live window resize lays out every frame; wait for it to end before re-laying out.
      guard !view.inLiveResize else { return }
      reloadIfSizeChanged()
    }

    private func reloadIfSizeChanged() {
      let size = scrollView.contentSize
      guard size.width > 0, size.height > 0 else { return }
      if lastLayoutSize == .zero {
        lastLayoutSize = size
        reloadChapter()
        return
      }
      guard size != lastLayoutSize else { return }
      lastLayoutSize = size
      reloadChapter(preservePosition: true)
    }

    func configure(
      preferences: EpubThemePreferences,
      colorScheme: ColorScheme,
      tapScrollPercentage: Double,
      animateTapTurns: Bool,
      overlayPreferences: EpubOverlayPreferences,
      showingControls: Bool,
      bookTitle: String?,
      onCenterTap: @escaping () -> Void,
      onEndReached: @escaping (ReaderNavigationAction) -> Void
    ) {
      let layoutAppearanceChanged = preferences != self.preferences || colorScheme != self.colorScheme
      self.preferences = preferences
      self.colorScheme = colorScheme
      self.tapScrollPercentage = tapScrollPercentage
      self.animateTapTurns = animateTapTurns
      self.overlayPreferences = overlayPreferences
      self.showingControls = showingControls
      self.bookTitle = bookTitle
      self.onCenterTap = onCenterTap
      self.onEndReached = onEndReached

      guard isViewLoaded else { return }
      view.layer?.backgroundColor = theme.platformBackgroundColor.cgColor
      errorView?.applyTheme(theme)
      infoOverlay?.apply(theme: theme)
      applyContainerInsets()
      updateOverlayLabels()

      let shouldLoadContent =
        !isContentReady && layoutTask == nil && !viewModel.isLoading && viewModel.hasContent
        && viewModel.errorMessage == nil
      if layoutAppearanceChanged || shouldLoadContent {
        reloadChapter(preservePosition: true)
      } else {
        navigateToTargetIfNeeded()
      }
    }

    private func applyContainerInsets() {
      guard let scrollConstraints else { return }
      let insets = viewModel.containerInsetsForLabels()
      scrollConstraints.top.constant = insets.top
      scrollConstraints.leading.constant = insets.left
      scrollConstraints.trailing.constant = insets.right
      scrollConstraints.bottom.constant = insets.bottom
    }

    private func updateOverlayLabels() {
      let location = viewModel.pageLocation(chapterIndex: currentChapterIndex, pageIndex: max(0, currentPageIndex))
      let content = WebPubInfoOverlaySupport.content(
        flowStyle: .scrolled,
        bookTitle: bookTitle,
        chapterTitle: location?.title,
        totalProgression: location.flatMap { viewModel.totalProgression(location: $0, chapterProgress: nil) },
        currentPageIndex: currentPageIndex,
        totalPagesInChapter: currentPageCount,
        showingControls: showingControls,
        isRTL: viewModel.publicationReadingProgression == .rtl || isHorizontalScrollAxis,
        overlayPreferences: overlayPreferences
      )
      infoOverlay?.update(content: content, animated: isContentReady)
    }

    private func showLoading() {
      isContentReady = false
      errorView?.removeFromSuperview()
      errorView = nil
      scrollView.alphaValue = 0.05
      loadingIndicator?.startAnimation(nil)
      updateOverlayLabels()
    }

    private func showContent() {
      isContentReady = true
      loadingIndicator?.stopAnimation(nil)
      scrollView.alphaValue = 1
    }

    private func showChapterError(_ error: Error) {
      documentView.cancelPendingTap()
      documentView.selectionController.clearSelection()
      viewportTaskToken += 1
      viewportTask?.cancel()
      viewportTask = nil
      materializingNavigationID = nil
      pendingViewportSnapshot = nil
      tapTurnAnimationToken += 1
      isAnimatingTapTurn = false
      viewportOwner = nil
      viewportSnapshot = nil
      viewportPagination = nil
      initialViewportLanding = nil
      preservedSourceOffset = nil
      continuousWritingMode = .horizontal
      document = nil
      linkRegions = nil
      documentView.document = nil
      documentView.frame = .zero
      viewModel.markChapterLoadFailed(currentChapterIndex)

      let size = viewportSize.width > 0 ? viewportSize : view.bounds.size
      let errorView = CoreTextChapterErrorView(
        message: CoreTextEpubError.message(for: error),
        theme: theme,
        onUseWebView: { [weak viewModel] in viewModel?.useWebViewForSession() }
      )
      errorView.frame = CGRect(origin: .zero, size: size)
      errorView.autoresizingMask = [.width, .height]
      errorView.onBackgroundClick = { [weak self] point, input in
        self?.handleTapZone(at: point, input: input)
      }
      scrollView.addSubview(errorView)
      self.errorView = errorView
      updatePageFromScroll()
      showContent()
    }

    private func reloadChapter(preservePosition: Bool = false) {
      documentView.speechLanguage = viewModel.publicationLanguage
      documentView.cancelPendingTap()
      documentView.selectionController.clearSelection()
      layoutGeneration += 1
      let generation = layoutGeneration
      layoutTask?.cancel()
      viewportTaskToken += 1
      viewportTask?.cancel()
      viewportTask = nil
      materializingNavigationID = nil
      pendingViewportSnapshot = nil
      tapTurnAnimationToken += 1
      isAnimatingTapTurn = false
      layoutOperation?.cancel()
      layoutTask = nil
      layoutOperation = nil

      let chapterIndex = max(
        0, min(viewModel.targetChapterIndex ?? viewModel.currentChapterIndex, viewModel.chapterCount - 1))
      let requestedProgression = viewModel.requestedProgression(for: chapterIndex)
      preservedSourceOffset =
        preservePosition && chapterIndex == currentChapterIndex
          && viewModel.targetPageIndex == nil && requestedProgression == nil
        ? topSourceOffset()
        : nil
      initialViewportLanding = nil
      continuousWritingMode = .horizontal
      viewportOwner = nil
      viewportSnapshot = nil
      viewportPagination = nil
      documentView.searchRange = nil
      documentView.pageBackground = nil
      documentView.pageBackgroundImage = nil
      document = nil
      linkRegions = nil
      showLoading()

      navigationID = viewModel.navigationID
      currentChapterIndex = chapterIndex
      currentPageIndex = max(0, viewModel.targetPageIndex ?? viewModel.currentPageIndex)
      restoreProgression = requestedProgression
      if restoreProgression == nil && preservePosition && viewModel.targetPageIndex == nil {
        let pageCount = viewModel.chapterPageCount(at: chapterIndex) ?? 0
        if pageCount > 0 {
          restoreProgression = (Double(currentPageIndex) + 0.5) / Double(pageCount)
        }
      }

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
          let measured = self.scrollView.contentSize
          let layoutSize =
            measured.width > 0 && measured.height > 0
            ? measured : self.viewModel.resolvedViewportSize ?? self.view.bounds.size
          let operation = CoreTextEpubLayoutOperation(
            rootURL: rootURL,
            chapterURL: chapterURL,
            preferences: self.preferences,
            theme: self.theme,
            flowStyle: .scrolled,
            viewportSize: layoutSize,
            publicationLanguage: self.viewModel.publicationLanguage,
            publicationReadingProgression: self.viewModel.publicationReadingProgression,
            generation: generation
          )
          self.layoutOperation = operation
          let layout = try await operation.makeScrolledLayout()
          guard generation == self.layoutGeneration else { return }
          switch layout {
          case .continuous(let scrollDocument, let writingMode):
            guard scrollDocument.contentSize.height > 0, scrollDocument.contentSize.width > 0 else {
              throw AppErrorType.noRenderablePages
            }
            self.viewportOwner = nil
            self.viewportSnapshot = nil
            self.continuousWritingMode = writingMode
            self.document = scrollDocument
            self.linkRegions = scrollDocument.interactionRegions(spineIndex: chapterIndex)
            self.layoutTask = nil
            self.layoutOperation = nil
            self.installInitialDocument()
          case .viewport(let owner, let initialSnapshot, let pageBackgroundImage):
            self.viewportOwner = owner
            self.documentView.pageBackground = owner.facts.pageBackground
            self.documentView.pageBackgroundImage = pageBackgroundImage
            let snapshot = try await self.materializeInitialViewport(
              owner: owner, initialSnapshot: initialSnapshot, viewportSize: layoutSize)
            guard generation == self.layoutGeneration else { return }
            guard snapshot.document.contentSize.height > 0 else { throw AppErrorType.noRenderablePages }
            self.installViewportSnapshot(snapshot)
            self.layoutTask = nil
            self.layoutOperation = nil
            self.installInitialDocument()
          }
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

    private func requestedInitialPage(pageCount: Int) -> Int {
      if viewModel.targetPageIndex == -1 {
        return pageCount - 1
      } else if let progression = viewModel.requestedProgression(for: currentChapterIndex) {
        return Int(floor(Double(pageCount) * progression))
      } else if let targetPage = viewModel.targetPageIndex {
        return targetPage
      } else if let progression = restoreProgression {
        return Int(floor(Double(pageCount) * progression))
      } else {
        return currentPageIndex
      }
    }

    private func materializeInitialViewport(
      owner: BrowserViewportLayoutOwner,
      initialSnapshot: BrowserViewportSnapshot,
      viewportSize: CGSize
    ) async throws -> BrowserViewportSnapshot {
      let estimatedHeight = initialSnapshot.document.contentHeight
      let pagination = CoreTextViewportPagination(
        sourceLength: (owner.facts.sourceText as NSString).length,
        pictureOffsets: owner.facts.pictureOffsets.offsets,
        viewportSize: viewportSize,
        fontScale: preferences.advancedLayout ? preferences.fontSize : 1,
        lineHeight: preferences.advancedLayout ? max(0.1, preferences.lineHeight) : 1.5
      )
      viewportPagination = pagination
      if let anchor = viewModel.pendingAnchorNavigation(for: currentChapterIndex)?.anchor {
        let anchorOffset = CoreTextEpubAnchorResolver.target(
          for: anchor, sourceText: owner.facts.sourceText, anchors: owner.facts.anchorOffsets
        )?.sourceOffset
        let estimatedY = anchorOffset.map { initialSnapshot.documentY(for: $0) } ?? 0
        return try await owner.layout(
          in: Self.viewportDemandRect(
            around: estimatedY, contentWidth: initialSnapshot.document.contentWidth,
            contentHeight: estimatedHeight, viewportHeight: viewportSize.height),
          anchorOffset: anchorOffset
        )
      }
      let targetOffset: Int
      let isLastPage: Bool
      if let preservedSourceOffset {
        targetOffset = preservedSourceOffset
        isLastPage = false
      } else {
        let requestedPage = max(0, min(pagination.pageCount - 1, requestedInitialPage(pageCount: pagination.pageCount)))
        isLastPage = requestedPage >= pagination.pageCount - 1
        targetOffset = isLastPage ? pagination.sourceLength : pagination.sourceOffset(for: requestedPage)
      }
      initialViewportLanding = (targetOffset, isLastPage)
      let estimatedY =
        isLastPage ? max(0, estimatedHeight - viewportSize.height) : initialSnapshot.documentY(for: targetOffset)
      return try await owner.layout(
        in: Self.viewportDemandRect(
          around: estimatedY, contentWidth: initialSnapshot.document.contentWidth,
          contentHeight: estimatedHeight, viewportHeight: viewportSize.height),
        anchorOffset: targetOffset
      )
    }

    private func installViewportSnapshot(
      _ snapshot: BrowserViewportSnapshot,
      anchorOffset: Int? = nil,
      previousAnchorY: CGFloat? = nil
    ) {
      // Defer estimate corrections until an animated tap turn lands so the
      // target never jumps mid-animation.
      if isAnimatingTapTurn, let anchorOffset, let previousAnchorY {
        pendingViewportSnapshot = (snapshot, anchorOffset, previousAnchorY)
        return
      }
      pendingViewportSnapshot = nil
      let scrollDocument = snapshot.document
      viewportSnapshot = snapshot
      document = scrollDocument
      linkRegions = scrollDocument.interactionRegions(spineIndex: currentChapterIndex)
      documentView.document = scrollDocument
      documentView.frame = CGRect(origin: .zero, size: scrollDocument.contentSize)
      var adjustedY = scrollView.contentView.bounds.origin.y
      var shifted = false
      if let anchorOffset, let previousAnchorY {
        let delta = snapshot.documentY(for: anchorOffset) - previousAnchorY
        if abs(delta) > 0.5 {
          adjustedY += delta
          shifted = true
        }
      }
      // Never fight a live scroll, fling, or rubber-band pull.
      if scrollInput.action == nil && NSEvent.pressedMouseButtons == 0 {
        adjustedY = min(maximumOffset, max(0, adjustedY))
      }
      if shifted || abs(adjustedY - scrollView.contentView.bounds.origin.y) > 0.01 {
        scrollView.contentView.setBoundsOrigin(CGPoint(x: 0, y: adjustedY))
        scrollView.reflectScrolledClipView(scrollView.contentView)
      }
      documentView.bindSelection(displayList: scrollDocument.displayList, sourceText: scrollDocument.sourceText)
      documentView.needsDisplay = true
    }

    private func installInitialDocument() {
      guard let document else { return }
      scrollView.hasVerticalScroller = !isHorizontalScrollAxis
      scrollView.hasHorizontalScroller = isHorizontalScrollAxis
      // A newer same-chapter request may have arrived while layout ran off the main thread.
      if (viewModel.targetChapterIndex ?? currentChapterIndex) == currentChapterIndex {
        navigationID = viewModel.navigationID
      }
      if viewportSnapshot == nil {
        documentView.document = document
        // Keep the document view at least viewport-wide from x = 0 so NSClipView
        // never snaps narrow vertical chapters to the left edge.
        let insetX = isHorizontalScrollAxis ? max(0, viewportSize.width - document.contentSize.width) : 0
        documentView.contentInsetX = insetX
        documentView.frame = CGRect(
          x: 0, y: 0,
          width: isHorizontalScrollAxis ? contentExtent : document.contentSize.width,
          height: document.contentSize.height
        )
        documentView.bindSelection(displayList: document.displayList, sourceText: document.sourceText)
        viewModel.updateChapterPageCount(currentPageCount, for: currentChapterIndex)
      } else {
        documentView.contentInsetX = 0
      }
      scrollView.contentView.setBoundsOrigin(.zero)
      scrollView.reflectScrolledClipView(scrollView.contentView)

      let viewportLanding = initialViewportLanding
      let preservedOffset = preservedSourceOffset
      restoreProgression = nil
      initialViewportLanding = nil
      if !navigateToPendingAnchor() {
        if let viewportLanding {
          let offset =
            viewportLanding.isLastPage
            ? maximumOffset : (viewportSnapshot?.documentY(for: viewportLanding.sourceOffset) ?? 0)
          let landingPage = viewportPagination.map {
            viewportLanding.isLastPage ? $0.pageCount - 1 : $0.pageIndex(forSourceOffset: viewportLanding.sourceOffset)
          }
          scrollToOffset(offset, animated: false, landingPageIndex: landingPage)
        } else {
          let requestedPage = requestedInitialPage(pageCount: currentPageCount)
          let pageIndex = preservedOffset != nil ? currentPageIndex : requestedPage
          scrollToPage(at: max(0, min(currentPageCount - 1, pageIndex)), animated: false)
        }
      }
      showContent()
      requestViewportLayoutIfNeeded()
    }

    // MARK: - Navigation

    private func navigateToTargetIfNeeded() {
      let targetChapter = viewModel.targetChapterIndex ?? currentChapterIndex
      if targetChapter != currentChapterIndex {
        reloadChapter(preservePosition: true)
        return
      }
      guard isContentReady else { return }
      if viewModel.targetChapterIndex == currentChapterIndex { navigationID = viewModel.navigationID }
      if errorView != nil {
        updatePageFromScroll()
        return
      }
      if let anchor = viewModel.pendingAnchorNavigation(for: currentChapterIndex)?.anchor {
        navigateToAnchor(anchor)
        return
      }
      guard document != nil, let targetPage = viewModel.targetPageIndex else { return }
      navigateToTargetPage(targetPage)
    }

    private func navigateToPendingAnchor() -> Bool {
      guard let anchor = viewModel.pendingAnchorNavigation(for: currentChapterIndex)?.anchor else { return false }
      navigateToAnchor(anchor)
      return true
    }

    private func navigateToAnchor(_ anchor: EpubContentAnchor) {
      guard let document else { return }
      if materializingNavigationID == viewModel.navigationID { return }
      let target = CoreTextEpubAnchorResolver.target(
        for: anchor, sourceText: document.sourceText, anchors: document.anchorOffsets)
      let sourceOffset = target?.sourceOffset
      if let owner = viewportOwner, let snapshot = viewportSnapshot {
        let estimatedY = sourceOffset.map { Self.documentY(for: $0, snapshot: snapshot, document: document) } ?? 0
        if !isMaterialized(offsetY: estimatedY, in: snapshot) {
          materializeForNavigation(owner: owner, snapshot: snapshot, around: estimatedY, anchorOffset: sourceOffset) {
            [weak self] in
            self?.applyAnchorLanding(anchor, target: target)
          }
          return
        }
      }
      applyAnchorLanding(anchor, target: target)
    }

    private func applyAnchorLanding(_ anchor: EpubContentAnchor, target: CoreTextEpubAnchorResolver.Target?) {
      let highlight = target?.highlightRange
      documentView.searchRange = highlight
      let sourceOffset = target?.sourceOffset
      let anchorRect = highlight.flatMap { document?.displayList.selectionRects(for: $0).first }
      let offset: CGFloat
      if isHorizontalScrollAxis {
        // Right-align the column that holds the anchor, resolving fragments in collapsed
        // whitespace, on pictures, or at chapter end to the next or last content.
        let columnRight =
          anchorRect?.maxX
          ?? sourceOffset.flatMap { offset in
            document.flatMap {
              CoreTextEpubAnchorResolver.contentRect(forFragmentOffset: offset, in: $0.displayList)?.maxX
            }
          }
        offset = (columnRight ?? contentExtent) - scrollExtent
      } else if let anchorRect {
        offset = anchorRect.minY
      } else if let sourceOffset, let document {
        offset = Self.documentY(for: sourceOffset, snapshot: viewportSnapshot, document: document)
      } else {
        offset = 0
      }
      scrollToOffset(offset, animated: false)
      updatePageFromScroll(resolvedAnchor: anchor, anchorWasFound: target != nil)
    }

    /// Document y showing a source offset: exact materialized text or picture geometry
    /// when available (a block picture's offset can otherwise map to the preceding
    /// paragraph), else the layout's offset mapping.
    private static func documentY(
      for sourceOffset: Int,
      snapshot: BrowserViewportSnapshot?,
      document: BrowserScrollDocument
    ) -> CGFloat {
      let displayList = snapshot?.document.displayList ?? document.displayList
      if let rect = CoreTextEpubAnchorResolver.exactContentRect(at: sourceOffset, in: displayList) {
        return rect.minY
      }
      return snapshot?.documentY(for: sourceOffset) ?? document.documentY(forCharOffset: sourceOffset)
    }

    private func navigateToTargetPage(_ targetPage: Int) {
      if materializingNavigationID == viewModel.navigationID { return }
      let pageIndex = targetPage < 0 ? currentPageCount - 1 : max(0, min(targetPage, currentPageCount - 1))
      if let owner = viewportOwner, let snapshot = viewportSnapshot, let pagination = viewportPagination {
        let isLastPage = pageIndex >= pagination.pageCount - 1
        let targetSourceOffset = isLastPage ? pagination.sourceLength : pagination.sourceOffset(for: pageIndex)
        let targetY = isLastPage ? maximumOffset : snapshot.documentY(for: targetSourceOffset)
        if !isMaterialized(offsetY: targetY, in: snapshot) {
          materializeForNavigation(owner: owner, snapshot: snapshot, around: targetY, anchorOffset: targetSourceOffset)
          {
            [weak self] in
            guard let self else { return }
            let updatedPage =
              targetPage < 0 ? self.currentPageCount - 1 : max(0, min(targetPage, self.currentPageCount - 1))
            if updatedPage != self.currentPageIndex {
              self.scrollToPage(at: updatedPage, animated: self.animateTapTurns)
            } else {
              self.updatePageFromScroll()
            }
          }
          return
        }
      }
      if pageIndex != currentPageIndex {
        scrollToPage(at: pageIndex, animated: animateTapTurns)
      } else {
        updatePageFromScroll()
      }
    }

    private func materializeForNavigation(
      owner: BrowserViewportLayoutOwner,
      snapshot: BrowserViewportSnapshot,
      around offsetY: CGFloat,
      anchorOffset: Int?,
      completion: @escaping () -> Void
    ) {
      viewportTaskToken += 1
      let token = viewportTaskToken
      viewportTask?.cancel()
      let generation = layoutGeneration
      let requestID = viewModel.navigationID
      materializingNavigationID = requestID
      let demand = Self.viewportDemandRect(
        around: offsetY, contentWidth: snapshot.document.contentWidth,
        contentHeight: snapshot.document.contentHeight, viewportHeight: scrollExtent)
      viewportTask = Task { [weak self] in
        do {
          let newSnapshot = try await owner.layout(in: demand, anchorOffset: anchorOffset)
          guard let self, generation == self.layoutGeneration, token == self.viewportTaskToken else { return }
          self.viewportTask = nil
          self.materializingNavigationID = nil
          // A newer in-viewport jump may have superseded this request while it laid out.
          guard requestID == self.viewModel.navigationID, !Task.isCancelled else { return }
          self.installViewportSnapshot(newSnapshot)
          completion()
        } catch {
          guard let self, generation == self.layoutGeneration, token == self.viewportTaskToken else { return }
          self.viewportTask = nil
          self.materializingNavigationID = nil
          guard requestID == self.viewModel.navigationID else { return }
          if case HTMLLayoutError.cancelled = error { return }
          if error is CancellationError { return }
          self.showChapterError(error)
        }
      }
    }

    private func isMaterialized(offsetY: CGFloat, in snapshot: BrowserViewportSnapshot) -> Bool {
      let bounds = snapshot.materializedBounds
      guard !bounds.isNull else { return false }
      let contentHeight = snapshot.document.contentSize.height
      let minY = max(0, offsetY)
      let maxY = min(contentHeight, offsetY + scrollExtent)
      return minY >= bounds.minY - 1 && maxY <= bounds.maxY + 1
    }

    private func requestViewportLayoutIfNeeded() {
      guard let owner = viewportOwner, let snapshot = viewportSnapshot,
        isContentReady, errorView == nil, viewportTask == nil
      else { return }
      let contentHeight = snapshot.document.contentSize.height
      guard contentHeight > scrollExtent else { return }
      let margin = scrollExtent
      let neededMinY = max(0, currentScrollOffset - margin)
      let neededMaxY = min(contentHeight, currentScrollOffset + scrollExtent + margin)
      let materialized = snapshot.materializedBounds
      if !materialized.isNull, neededMinY >= materialized.minY - 1, neededMaxY <= materialized.maxY + 1 {
        return
      }
      let anchorY = max(0, currentScrollOffset)
      let anchorOffset = snapshot.sourceOffset(at: anchorY)
      let previousAnchorY = snapshot.documentY(for: anchorOffset)
      let demand = Self.viewportDemandRect(
        around: anchorY, contentWidth: snapshot.document.contentWidth,
        contentHeight: contentHeight, viewportHeight: scrollExtent, overscanScreens: 2.5)
      let generation = layoutGeneration
      viewportTaskToken += 1
      let token = viewportTaskToken
      viewportTask = Task { [weak self] in
        do {
          let newSnapshot = try await owner.layout(in: demand, anchorOffset: anchorOffset)
          guard let self, generation == self.layoutGeneration, token == self.viewportTaskToken, !Task.isCancelled
          else { return }
          self.viewportTask = nil
          self.installViewportSnapshot(newSnapshot, anchorOffset: anchorOffset, previousAnchorY: previousAnchorY)
          if self.pendingViewportSnapshot == nil {
            self.updatePageFromScroll()
            self.requestViewportLayoutIfNeeded()
          }
        } catch {
          guard let self, generation == self.layoutGeneration, token == self.viewportTaskToken else { return }
          self.viewportTask = nil
          if case HTMLLayoutError.cancelled = error { return }
          if error is CancellationError { return }
          self.showChapterError(error)
        }
      }
    }

    nonisolated private static func viewportDemandRect(
      around offsetY: CGFloat,
      contentWidth: CGFloat,
      contentHeight: CGFloat,
      viewportHeight: CGFloat,
      overscanScreens: CGFloat = 2
    ) -> CGRect {
      let extent = max(1, viewportHeight)
      let overscan = extent * overscanScreens
      let minY = max(0, offsetY - overscan)
      let upperContent = max(contentHeight, offsetY + extent)
      let maxY = min(upperContent, offsetY + extent + overscan)
      return CGRect(x: 0, y: minY, width: max(1, contentWidth), height: max(1, maxY - minY))
    }

    /// A character a relayout already restored is held while the reader stays
    /// at its landing, clamped to the chapter end when a shorter layout puts
    /// it past `maximumOffset`.
    private func topSourceOffset() -> Int? {
      guard let snapshot = viewportSnapshot else { return preservedSourceOffset }
      let topY = max(0, currentScrollOffset)
      if let preservedSourceOffset {
        let landingY = min(maximumOffset, max(0, snapshot.documentY(for: preservedSourceOffset)))
        if abs(landingY - topY) <= 0.5 {
          return preservedSourceOffset
        }
      }
      var best: (minY: CGFloat, offset: Int)?
      for item in snapshot.document.displayList.items {
        let range: NSRange
        let rect: CGRect
        switch item {
        case .text(let text) where text.sourceRange.length > 0:
          range = text.sourceRange
          rect = text.rect.rawValue
        case .image(let image) where !image.isBackgroundPaint:
          range = image.sourceRange
          rect = image.rect.rawValue
        default:
          continue
        }
        guard rect.maxY > topY + 0.5 else { continue }
        if let current = best {
          guard
            rect.minY < current.minY - 0.5
              || (abs(rect.minY - current.minY) <= 0.5 && range.location < current.offset)
          else { continue }
        }
        best = (rect.minY, range.location)
      }
      return best?.offset ?? snapshot.sourceOffset(at: topY)
    }

    // MARK: - Scrolling

    @objc private func clipViewBoundsDidChange() {
      documentView.visibleRectDidChange()
      guard isContentReady else { return }
      requestViewportLayoutIfNeeded()
    }

    private func setScrollOrigin(_ offset: CGFloat) {
      let target = min(maximumOffset, max(0, offset))
      let point = isHorizontalScrollAxis ? CGPoint(x: target, y: 0) : CGPoint(x: 0, y: target)
      scrollView.contentView.setBoundsOrigin(point)
      scrollView.reflectScrolledClipView(scrollView.contentView)
    }

    private func scrollToPage(at pageIndex: Int, animated: Bool) {
      let clampedPage = max(0, min(currentPageCount - 1, pageIndex))
      let targetOffset: CGFloat
      let landingPageIndex: Int?
      if let pagination = viewportPagination, let snapshot = viewportSnapshot {
        if clampedPage >= pagination.pageCount - 1 {
          targetOffset = maximumOffset
        } else {
          targetOffset = snapshot.documentY(for: pagination.sourceOffset(for: clampedPage))
        }
        landingPageIndex = clampedPage
      } else {
        let forwardOffset = scrollPagination.offset(for: clampedPage)
        targetOffset = isHorizontalScrollAxis ? maximumOffset - forwardOffset : forwardOffset
        landingPageIndex = nil
      }
      scrollToOffset(targetOffset, animated: animated, landingPageIndex: landingPageIndex)
    }

    private func scrollToOffset(
      _ offset: CGFloat, animated: Bool, landingPageIndex: Int? = nil, origin: EpubPositionOrigin = .layout
    ) {
      let target = min(maximumOffset, max(0, offset))
      if animated && !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
        tapTurnAnimationToken += 1
        let token = tapTurnAnimationToken
        let generation = layoutGeneration
        isAnimatingTapTurn = true
        NSAnimationContext.runAnimationGroup { context in
          context.duration = 0.25
          context.allowsImplicitAnimation = true
          let point = self.isHorizontalScrollAxis ? CGPoint(x: target, y: 0) : CGPoint(x: 0, y: target)
          self.scrollView.contentView.animator().setBoundsOrigin(point)
          self.scrollView.reflectScrolledClipView(self.scrollView.contentView)
        } completionHandler: { [weak self] in
          Task { @MainActor in
            guard let self, generation == self.layoutGeneration, token == self.tapTurnAnimationToken else { return }
            self.isAnimatingTapTurn = false
            if let pending = self.pendingViewportSnapshot {
              self.installViewportSnapshot(
                pending.snapshot, anchorOffset: pending.anchorOffset, previousAnchorY: pending.previousAnchorY)
            }
            self.updatePageFromScroll(origin: origin, landingPageIndex: landingPageIndex)
            self.requestViewportLayoutIfNeeded()
          }
        }
      } else {
        setScrollOrigin(target)
        updatePageFromScroll(origin: origin, landingPageIndex: landingPageIndex)
      }
    }

    private func updatePageFromScroll(
      origin: EpubPositionOrigin = .layout, resolvedAnchor: EpubContentAnchor? = nil,
      anchorWasFound: Bool = true,
      landingPageIndex: Int? = nil
    ) {
      guard navigationID == viewModel.navigationID, document != nil || errorView != nil else { return }
      let pageIndex: Int
      if let landingPageIndex {
        pageIndex = max(0, min(currentPageCount - 1, landingPageIndex))
      } else if let pagination = viewportPagination, let snapshot = viewportSnapshot {
        let offsetY = max(0, currentScrollOffset)
        if currentScrollOffset >= maximumOffset - 1 {
          pageIndex = pagination.pageCount - 1
        } else {
          let base = pagination.pageIndex(forSourceOffset: snapshot.sourceOffset(at: offsetY))
          if base + 1 < pagination.pageCount,
            snapshot.documentY(for: pagination.sourceOffset(for: base + 1)) <= offsetY + 0.5
          {
            pageIndex = base + 1
          } else {
            pageIndex = base
          }
        }
      } else {
        let forwardOffset = isHorizontalScrollAxis ? maximumOffset - currentScrollOffset : currentScrollOffset
        pageIndex = scrollPagination.pageIndex(at: forwardOffset)
      }
      currentPageIndex = pageIndex
      updateOverlayLabels()
      viewModel.receiveLanding(
        EpubPageLanding(
          chapterIndex: currentChapterIndex,
          pageIndex: pageIndex,
          layout: errorView != nil ? .failed : .content(pageCount: currentPageCount),
          navigationID: navigationID,
          origin: origin, anchorWasFound: anchorWasFound,
          resolvedAnchor: resolvedAnchor,
          persistsPageCount: viewportPagination == nil
        )
      )
    }

    // MARK: - Input

    private func handleLinkClick(at point: CGPoint, input: ReaderNavigationAction) -> Bool {
      guard isContentReady, errorView == nil, let linkRegions,
        let region = linkRegions.hitTest(CGPoint(x: point.x - documentView.contentInsetX, y: point.y)),
        let chapterURL = viewModel.chapterURL(at: currentChapterIndex),
        let url = URL(string: region.href, relativeTo: chapterURL)
      else { return false }
      viewModel.followLink(EpubLinkActivation(url: url, input: input))
      return true
    }

    /// `point` is viewport-relative (captured at click time by the surface).
    private func handleTapZone(at point: CGPoint, input: ReaderNavigationAction) {
      guard isContentReady else { return }
      let size = viewportSize
      guard size.width > 0, size.height > 0 else { return }
      let action = TapZoneHelper.action(
        normalizedX: point.x / size.width,
        normalizedY: point.y / size.height,
        tapZoneMode: AppConfig.epubTapZoneMode,
        tapZoneInversionMode: AppConfig.epubTapZoneInversionMode,
        readingDirection: isHorizontalScrollAxis ? .rtl : .vertical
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

    private func navigateStep(offset: Int, input: ReaderNavigationAction) {
      let step = scrollExtent * CGFloat(tapScrollPercentage / 100)
      let currentOffset = currentScrollOffset
      let forwardAtEnd = isHorizontalScrollAxis ? currentOffset <= 1 : currentOffset >= maximumOffset - 1
      let backwardAtStart = isHorizontalScrollAxis ? currentOffset >= maximumOffset - 1 : currentOffset <= 1
      if offset > 0, forwardAtEnd {
        navigateChapter(offset: 1, input: input)
        return
      }
      if offset < 0, backwardAtStart {
        navigateChapter(offset: -1, input: input)
        return
      }
      let axisSign: CGFloat = isHorizontalScrollAxis ? -1 : 1
      scrollToOffset(
        currentOffset + step * CGFloat(offset) * axisSign, animated: animateTapTurns, origin: .navigation(input))
    }

    private func navigateChapter(offset: Int, input: ReaderNavigationAction) {
      let targetChapter = currentChapterIndex + offset
      guard viewModel.chapterCount > targetChapter, targetChapter >= 0 else {
        if offset > 0 { onEndReached(input) }
        return
      }
      viewModel.navigateToPage(
        chapterIndex: targetChapter, pageIndex: offset > 0 ? 0 : -1, input: input)
    }
  }
#endif
