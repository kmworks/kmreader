#if os(iOS)
  import SwiftUI
  import UIKit
  import YueduCoreText

  @MainActor
  final class CoreTextScrolledEpubViewController: UIViewController, UIScrollViewDelegate, UIGestureRecognizerDelegate {
    private let viewModel: EpubReaderViewModel
    private var preferences: EpubThemePreferences
    private var colorScheme: ColorScheme
    private var tapScrollPercentage: Double
    private var animateTapTurns: Bool
    private var onEndReached: (ReaderNavigationAction) -> Void
    private var tapZoneMode: TapZoneMode
    private var tapZoneInversionMode: TapZoneInversionMode

    private var scrollView: UIScrollView!
    private var pageBackgroundView: CoreTextPageBackgroundView?
    private var documentView: CoreTextContinuousDocumentView!
    private var document: BrowserScrollDocument?
    private var linkRegions: LinkInteractionRegionSet?
    private var loadingIndicator: UIActivityIndicatorView?
    private var errorView: CoreTextChapterErrorView?
    private var tapRecognizer: UITapGestureRecognizer?
    private var longPressRecognizer: UILongPressGestureRecognizer?
    private let selectionController = CoreTextTextSelectionController()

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
    private var preservedSourceOffset: Int?
    private var initialViewportLanding: (sourceOffset: Int, isLastPage: Bool)?
    private var layoutGeneration = 0
    private var navigationID = UUID()
    private var currentChapterIndex: Int
    private var currentPageIndex: Int
    private var restoreProgression: Double?
    private var continuousWritingMode: ReaderWritingMode = .horizontal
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
      tapScrollPercentage: Double,
      animateTapTurns: Bool,
      onEndReached: @escaping (ReaderNavigationAction) -> Void,
      tapZoneMode: TapZoneMode,
      tapZoneInversionMode: TapZoneInversionMode
    ) {
      self.viewModel = viewModel
      self.preferences = preferences
      self.colorScheme = colorScheme
      self.tapScrollPercentage = tapScrollPercentage
      self.animateTapTurns = animateTapTurns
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
      viewportTask?.cancel()
      layoutOperation = nil
    }

    private var theme: ReaderTheme {
      preferences.resolvedTheme(for: colorScheme)
    }

    private var viewportHeight: CGFloat {
      max(1, scrollView?.bounds.height ?? 1)
    }

    private var viewportWidth: CGFloat {
      max(1, scrollView?.bounds.width ?? 1)
    }

    /// Vertical-rl continuous chapters extend along x from the right edge;
    /// viewport-laid-out horizontal chapters always scroll along y.
    private var isHorizontalScrollAxis: Bool {
      viewportOwner == nil && continuousWritingMode == .verticalRTL
    }

    private var scrollExtent: CGFloat {
      isHorizontalScrollAxis ? viewportWidth : viewportHeight
    }

    private var contentExtent: CGFloat {
      guard let document else { return 0 }
      return isHorizontalScrollAxis ? max(document.contentSize.width, viewportWidth) : document.contentSize.height
    }

    private var maximumOffset: CGFloat {
      max(0, contentExtent - scrollExtent)
    }

    private var currentScrollOffset: CGFloat {
      isHorizontalScrollAxis ? scrollView.contentOffset.x : scrollView.contentOffset.y
    }

    private func setScrollOffset(_ offset: CGFloat, animated: Bool) {
      let target = min(maximumOffset, max(0, offset))
      let point = isHorizontalScrollAxis ? CGPoint(x: target, y: 0) : CGPoint(x: 0, y: target)
      scrollView.setContentOffset(point, animated: animated)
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
      selectionController.onGestureEnd = { [weak self] in
        self?.requestViewportLayoutIfNeeded()
      }
      setupScrollView()
      setupGestures()
      showLoading()
    }

    override func viewDidDisappear(_ animated: Bool) {
      super.viewDidDisappear(animated)
      if view.window == nil { selectionController.clearSelection() }
    }

    override func viewDidLayoutSubviews() {
      super.viewDidLayoutSubviews()
      let size = scrollView.bounds.size
      guard size.width > 0, size.height > 0 else { return }
      viewModel.updateViewport(size: view.bounds.size)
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
      onEndReached: @escaping (ReaderNavigationAction) -> Void,
      tapZoneMode: TapZoneMode,
      tapZoneInversionMode: TapZoneInversionMode
    ) {
      let layoutAppearanceChanged =
        preferences != self.preferences
        || colorScheme != self.colorScheme

      self.preferences = preferences
      self.colorScheme = colorScheme
      self.tapScrollPercentage = tapScrollPercentage
      self.animateTapTurns = animateTapTurns
      self.onEndReached = onEndReached
      self.tapZoneMode = tapZoneMode
      self.tapZoneInversionMode = tapZoneInversionMode

      view.backgroundColor = theme.uiColorBackground
      applyPageBackground(pageBackgroundView?.pageBackground, image: pageBackgroundView?.backgroundImage)
      applyContainerInsets()
      refreshRunningLabels()

      let shouldLoadContent =
        !isContentReady && layoutTask == nil && !viewModel.isLoading && viewModel.hasContent
        && viewModel.errorMessage == nil
      if layoutAppearanceChanged || shouldLoadContent {
        reloadChapter(preservePosition: true)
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

    private func setupScrollView() {
      let backgroundView = CoreTextPageBackgroundView(frame: .zero)
      backgroundView.isUserInteractionEnabled = false
      backgroundView.isHidden = true
      backgroundView.translatesAutoresizingMaskIntoConstraints = false
      view.addSubview(backgroundView)
      NSLayoutConstraint.activate([
        backgroundView.topAnchor.constraint(equalTo: view.topAnchor),
        backgroundView.leadingAnchor.constraint(equalTo: view.leadingAnchor),
        backgroundView.trailingAnchor.constraint(equalTo: view.trailingAnchor),
        backgroundView.bottomAnchor.constraint(equalTo: view.bottomAnchor),
      ])
      pageBackgroundView = backgroundView

      scrollView = UIScrollView(frame: .zero)
      scrollView.delegate = self
      scrollView.alwaysBounceVertical = true
      scrollView.showsVerticalScrollIndicator = false
      scrollView.showsHorizontalScrollIndicator = false
      scrollView.contentInsetAdjustmentBehavior = .never
      scrollView.backgroundColor = theme.uiColorBackground
      view.addSubview(scrollView)
      scrollView.translatesAutoresizingMaskIntoConstraints = false
      let containerInsets = viewModel.containerInsetsForLabels().uiEdgeInsets
      let top = scrollView.topAnchor.constraint(equalTo: topAnchor, constant: containerInsets.top)
      let leading = scrollView.leadingAnchor.constraint(equalTo: leadingAnchor, constant: containerInsets.left)
      let trailing = trailingAnchor.constraint(equalTo: scrollView.trailingAnchor, constant: containerInsets.right)
      let bottom = bottomAnchor.constraint(equalTo: scrollView.bottomAnchor, constant: containerInsets.bottom)
      containerConstraints = (top, leading, trailing, bottom)
      NSLayoutConstraint.activate([top, leading, trailing, bottom])

      runningLabelsView = EpubRunningLabelsView.install(in: view, container: scrollView)

      documentView = CoreTextContinuousDocumentView(frame: .zero)
      scrollView.addSubview(documentView)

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
      tapRecognizer.require(toFail: scrollView.panGestureRecognizer)
      let longPressRecognizer = UILongPressGestureRecognizer(target: self, action: #selector(handleLongPress(_:)))
      longPressRecognizer.delegate = self
      longPressRecognizer.cancelsTouchesInView = true
      scrollView.panGestureRecognizer.require(toFail: longPressRecognizer)
      for handlePan in selectionController.handlePanRecognizers {
        scrollView.panGestureRecognizer.require(toFail: handlePan)
      }
      tapRecognizer.require(toFail: longPressRecognizer)
      view.addGestureRecognizer(longPressRecognizer)
      view.addGestureRecognizer(tapRecognizer)
      self.tapRecognizer = tapRecognizer
      self.longPressRecognizer = longPressRecognizer
    }

    private func imageTarget(at point: CGPoint) -> EpubImageTarget? {
      guard isContentReady, errorView == nil, let document,
        let chapterURL = viewModel.chapterURL(at: currentChapterIndex),
        let rootURL = viewModel.resourceRootURL
      else { return nil }
      return CoreTextImageHitTest.target(
        in: document.displayList,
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
          pageCount: currentPageCount,
          isContent: isContentReady && errorView == nil
        )
      )
    }

    private func showLoading() {
      isContentReady = false
      errorView?.removeFromSuperview()
      errorView = nil
      scrollView.alpha = 0.05
      loadingIndicator?.startAnimating()
      refreshRunningLabels()
    }

    private func showChapterError(_ error: Error) {
      selectionController.clearSelection()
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
      applyPageBackground(nil, image: nil)
      document = nil
      linkRegions = nil
      documentView.document = nil
      documentView.frame = .zero
      let errorView = CoreTextChapterErrorView(
        message: CoreTextEpubError.message(for: error), theme: theme,
        onUseWebView: { [weak viewModel] in viewModel?.useWebViewForSession() })
      let viewportSize = scrollView.bounds.size
      errorView.frame = CGRect(origin: .zero, size: viewportSize)
      scrollView.addSubview(errorView)
      scrollView.contentSize = viewportSize
      scrollView.alwaysBounceVertical = true
      scrollView.alwaysBounceHorizontal = false
      self.errorView = errorView
      viewModel.markChapterLoadFailed(currentChapterIndex)
      refreshRunningLabels()
      scrollToPage(at: 0, animated: false)
      showContent()
    }

    private func showContent() {
      isContentReady = true
      loadingIndicator?.stopAnimating()
      scrollView.alpha = 1
      refreshRunningLabels()
    }

    private func reloadChapter(preservePosition: Bool = false) {
      selectionController.speechLanguage = viewModel.publicationLanguage
      selectionController.clearSelection()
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
      // Incremental layouts restore the exact source character across geometry
      // or appearance changes instead of re-applying a height-based fraction.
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
      documentView?.searchRange = nil
      documentView?.pageBackground = nil
      documentView?.pageBackgroundImage = nil
      applyPageBackground(nil, image: nil)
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
          let measuredViewportSize = self.scrollView.bounds.size
          let viewportSize =
            measuredViewportSize.width > 0 && measuredViewportSize.height > 0
            ? measuredViewportSize
            : self.viewModel.resolvedViewportSize ?? self.view.bounds.size
          let operation = CoreTextEpubLayoutOperation(
            rootURL: rootURL,
            chapterURL: chapterURL,
            preferences: self.preferences,
            theme: self.theme,
            flowStyle: .scrolled,
            viewportSize: viewportSize,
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
            self.layoutOperation = nil
            self.installInitialDocument()
          case .viewport(let owner, let initialSnapshot, let pageBackgroundImage):
            self.viewportOwner = owner
            self.documentView.pageBackground = owner.facts.pageBackground
            self.documentView.pageBackgroundImage = pageBackgroundImage
            self.applyPageBackground(owner.facts.pageBackground, image: pageBackgroundImage)
            let snapshot = try await self.materializeInitialViewport(
              owner: owner,
              initialSnapshot: initialSnapshot,
              viewportSize: viewportSize
            )
            guard generation == self.layoutGeneration else { return }
            guard snapshot.document.contentSize.height > 0 else {
              throw AppErrorType.noRenderablePages
            }
            self.installViewportSnapshot(snapshot)
            self.layoutOperation = nil
            self.installInitialDocument()
          }
        } catch {
          guard generation == self.layoutGeneration else { return }
          if case HTMLLayoutError.cancelled = error { return }
          if error is CancellationError { return }
          self.showChapterError(error)
        }
      }
    }

    private func applyPageBackground(_ background: BrowserPageBackground?, image: UIImage?) {
      pageBackgroundView?.pageBackground = background
      pageBackgroundView?.backgroundImage = image
      let isDrawnBehind = pageBackgroundView?.isHidden == false
      scrollView?.backgroundColor = isDrawnBehind ? .clear : theme.uiColorBackground
    }

    /// First materialized character at or below the viewport top. Unlike
    /// `snapshot.sourceOffset(at:)`, a line boundary never snaps to the line
    /// above. A character a relayout already restored is held while the reader
    /// stays at its landing (clamped to the chapter end when a shorter layout
    /// puts it past `maximumOffset`), so relayouts do not creep upward.
    private func topSourceOffset() -> Int? {
      guard let snapshot = viewportSnapshot else { return preservedSourceOffset }
      let topY = max(0, scrollView.contentOffset.y)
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

    private func materializeInitialViewport(
      owner: BrowserViewportLayoutOwner,
      initialSnapshot: BrowserViewportSnapshot,
      viewportSize: CGSize
    ) async throws -> BrowserViewportSnapshot {
      let estimatedHeight = initialSnapshot.document.contentHeight
      // Built for every viewport chapter, including anchor landings, so logical
      // pages never fall back to estimated heights.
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
        let demand = Self.viewportDemandRect(
          around: estimatedY,
          contentWidth: initialSnapshot.document.contentWidth,
          contentHeight: estimatedHeight,
          viewportHeight: viewportSize.height
        )
        return try await owner.layout(in: demand, anchorOffset: anchorOffset)
      }
      let targetOffset: Int
      let isLastPage: Bool
      if let preservedSourceOffset {
        targetOffset = preservedSourceOffset
        isLastPage = false
      } else {
        let requestedPage = max(0, min(pagination.pageCount - 1, requestedInitialPage(pageCount: pagination.pageCount)))
        isLastPage = requestedPage >= pagination.pageCount - 1
        // Anchor the last page to the chapter's end so the session measures the real tail.
        targetOffset = isLastPage ? pagination.sourceLength : pagination.sourceOffset(for: requestedPage)
      }
      initialViewportLanding = (targetOffset, isLastPage)
      let estimatedY =
        isLastPage ? max(0, estimatedHeight - viewportSize.height) : initialSnapshot.documentY(for: targetOffset)
      let demand = Self.viewportDemandRect(
        around: estimatedY,
        contentWidth: initialSnapshot.document.contentWidth,
        contentHeight: estimatedHeight,
        viewportHeight: viewportSize.height
      )
      return try await owner.layout(in: demand, anchorOffset: targetOffset)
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
      let scrollDocument = snapshot.document
      pendingViewportSnapshot = nil
      viewportSnapshot = snapshot
      document = scrollDocument
      linkRegions = scrollDocument.interactionRegions(spineIndex: currentChapterIndex)
      documentView.document = scrollDocument
      documentView.frame = CGRect(origin: .zero, size: scrollDocument.contentSize)
      scrollView.contentSize = scrollDocument.contentSize
      var adjustedY = scrollView.contentOffset.y
      if let anchorOffset, let previousAnchorY {
        let delta = snapshot.documentY(for: anchorOffset) - previousAnchorY
        if abs(delta) > 0.5 {
          // Adjust the property directly: `setContentOffset(_:animated:)` would
          // interrupt an in-flight deceleration.
          adjustedY += delta
        }
      }
      // Never fight an active drag, fling, or rubber-band pull; only settle an
      // idle offset that a shorter measured height left past the end.
      if !scrollView.isTracking && !scrollView.isDecelerating {
        adjustedY = min(maximumOffset, max(0, adjustedY))
      }
      if abs(adjustedY - scrollView.contentOffset.y) > 0.01 {
        scrollView.contentOffset.y = adjustedY
      }
      selectionController.bind(
        contentView: documentView,
        displayList: scrollDocument.displayList,
        sourceText: scrollDocument.sourceText,
        scrollView: scrollView
      )
      updateDocumentVisibleRect(forceRedraw: true)
    }

    private func installInitialDocument() {
      guard let document else { return }
      if viewportSnapshot == nil {
        documentView.document = document
        selectionController.bind(
          contentView: documentView,
          displayList: document.displayList,
          sourceText: document.sourceText,
          scrollView: scrollView
        )
        let originX = isHorizontalScrollAxis ? max(0, viewportWidth - document.contentSize.width) : 0
        documentView.frame = CGRect(
          x: originX, y: 0, width: document.contentSize.width, height: document.contentSize.height)
        scrollView.contentSize = CGSize(
          width: isHorizontalScrollAxis ? contentExtent : document.contentSize.width,
          height: document.contentSize.height
        )
        scrollView.contentOffset = .zero
        viewModel.updateChapterPageCount(currentPageCount, for: currentChapterIndex)
      }
      scrollView.alwaysBounceVertical = !isHorizontalScrollAxis
      scrollView.alwaysBounceHorizontal = isHorizontalScrollAxis

      let viewportLanding = initialViewportLanding
      // A newer same-chapter request may have arrived while layout ran off the main thread.
      if (viewModel.targetChapterIndex ?? currentChapterIndex) == currentChapterIndex {
        navigationID = viewModel.navigationID
      }
      let preservedOffset = preservedSourceOffset
      restoreProgression = nil
      initialViewportLanding = nil
      if !navigateToPendingAnchor() {
        if let viewportLanding {
          // Land on the source character the first transaction laid out, which
          // is always inside `materializedBounds`.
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
      updateDocumentVisibleRect(forceRedraw: true)
      showContent()
      requestViewportLayoutIfNeeded()
    }

    private var scrollPagination: EpubScrollPagination {
      EpubScrollPagination(contentHeight: contentExtent, viewportHeight: scrollExtent)
    }

    /// Scroll offset of a measured continuous page; vertical-rl reads from the
    /// right edge, so page 0 sits at `maximumOffset` and the last page at 0.
    private func continuousOffset(forPage pageIndex: Int) -> CGFloat {
      let forwardOffset = scrollPagination.offset(for: pageIndex)
      return isHorizontalScrollAxis ? maximumOffset - forwardOffset : forwardOffset
    }

    private func continuousPageIndex(atOffset offset: CGFloat) -> Int {
      let forwardOffset = isHorizontalScrollAxis ? maximumOffset - offset : offset
      return scrollPagination.pageIndex(at: forwardOffset)
    }

    private var currentPageCount: Int {
      viewportPagination?.pageCount ?? scrollPagination.pageCount
    }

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
      guard let anchor = viewModel.pendingAnchorNavigation(for: currentChapterIndex)?.anchor else {
        return false
      }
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
        offset = (columnRight ?? contentExtent) - viewportWidth
      } else if let anchorRect {
        offset = anchorRect.minY
      } else if let sourceOffset, let document {
        offset = Self.documentY(for: sourceOffset, snapshot: viewportSnapshot, document: document)
      } else {
        offset = 0
      }
      setScrollOffset(offset, animated: false)
      updateDocumentVisibleRect(forceRedraw: true)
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
        around: offsetY,
        contentWidth: snapshot.document.contentWidth,
        contentHeight: snapshot.document.contentHeight,
        viewportHeight: viewportHeight
      )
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
      let maxY = min(contentHeight, offsetY + viewportHeight)
      return minY >= bounds.minY - 1 && maxY <= bounds.maxY + 1
    }

    private func requestViewportLayoutIfNeeded() {
      guard let owner = viewportOwner, let snapshot = viewportSnapshot,
        isContentReady, errorView == nil, viewportTask == nil,
        !selectionController.isGestureActive
      else { return }
      let contentHeight = snapshot.document.contentSize.height
      guard contentHeight > viewportHeight else { return }
      let margin = viewportHeight
      let neededMinY = max(0, scrollView.contentOffset.y - margin)
      let neededMaxY = min(contentHeight, scrollView.contentOffset.y + viewportHeight + margin)
      let materialized = snapshot.materializedBounds
      if !materialized.isNull, neededMinY >= materialized.minY - 1, neededMaxY <= materialized.maxY + 1 {
        return
      }
      let anchorY = max(0, scrollView.contentOffset.y)
      let anchorOffset = snapshot.sourceOffset(at: anchorY)
      let previousAnchorY = snapshot.documentY(for: anchorOffset)
      let demand = Self.viewportDemandRect(
        around: anchorY,
        contentWidth: snapshot.document.contentWidth,
        contentHeight: contentHeight,
        viewportHeight: viewportHeight,
        overscanScreens: 2.5
      )
      let generation = layoutGeneration
      viewportTaskToken += 1
      let token = viewportTaskToken
      viewportTask = Task { [weak self] in
        do {
          let newSnapshot = try await owner.layout(in: demand, anchorOffset: anchorOffset)
          guard let self, generation == self.layoutGeneration, token == self.viewportTaskToken,
            !Task.isCancelled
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

    private func updateDocumentVisibleRect(forceRedraw: Bool = false) {
      guard documentView != nil, scrollView != nil else { return }
      let visibleRect = documentView.convert(scrollView.bounds, from: scrollView)
      documentView.updateVisibleRect(visibleRect, forceRedraw: forceRedraw)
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
        // The page's start character is at the viewport top; line-level
        // `sourceOffset(at:)` would snap back to the line's first character.
        landingPageIndex = clampedPage
      } else {
        targetOffset = continuousOffset(forPage: clampedPage)
        landingPageIndex = nil
      }
      scrollToOffset(targetOffset, animated: animated, landingPageIndex: landingPageIndex)
    }

    private func scrollToOffset(
      _ offset: CGFloat, animated: Bool, landingPageIndex: Int? = nil, origin: EpubPositionOrigin = .layout
    ) {
      let target = min(maximumOffset, max(0, offset))
      if animated {
        tapTurnAnimationToken += 1
        let token = tapTurnAnimationToken
        let generation = layoutGeneration
        isAnimatingTapTurn = true
        UIView.animate(withDuration: 0.3, delay: 0, options: [.allowUserInteraction, .beginFromCurrentState]) {
          self.setScrollOffset(target, animated: false)
        } completion: { [weak self] _ in
          guard let self, generation == self.layoutGeneration, token == self.tapTurnAnimationToken else { return }
          self.isAnimatingTapTurn = false
          if let pending = self.pendingViewportSnapshot {
            self.installViewportSnapshot(
              pending.snapshot, anchorOffset: pending.anchorOffset, previousAnchorY: pending.previousAnchorY)
          }
          self.updatePageFromScroll(origin: origin, landingPageIndex: landingPageIndex)
          self.requestViewportLayoutIfNeeded()
        }
      } else {
        setScrollOffset(target, animated: false)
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
        let offsetY = max(0, scrollView.contentOffset.y)
        if scrollView.contentOffset.y >= maximumOffset - 1 {
          pageIndex = pagination.pageCount - 1
        } else {
          // `sourceOffset(at:)` snaps back to the start of the line at `offsetY`,
          // which may precede a mid-line page start; bump when the next page's
          // start is already at or above the viewport top.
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
        pageIndex = continuousPageIndex(atOffset: currentScrollOffset)
      }
      currentPageIndex = pageIndex
      refreshRunningLabels()
      viewModel.receiveLanding(
        EpubPageLanding(
          chapterIndex: currentChapterIndex, pageIndex: pageIndex,
          layout: errorView != nil ? .failed : .content(pageCount: currentPageCount), navigationID: navigationID,
          origin: origin, anchorWasFound: anchorWasFound, resolvedAnchor: resolvedAnchor,
          persistsPageCount: viewportPagination == nil
        ))
    }

    @objc private func handleLongPress(_ recognizer: UILongPressGestureRecognizer) {
      let point = recognizer.location(in: documentView)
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

    @objc private func handleTap(_ recognizer: ReaderTapGestureRecognizer) {
      guard let input = recognizer.tapInput else { return }
      guard isContentReady else { return }
      if selectionController.handleTap(at: recognizer.location(in: documentView)) { return }
      let tapLocation = recognizer.location(in: view)
      if let linkRegions,
        let region = linkRegions.hitTest(recognizer.location(in: documentView)),
        let chapterURL = viewModel.chapterURL(at: currentChapterIndex),
        let url = URL(string: region.href, relativeTo: chapterURL)
      {
        viewModel.followLink(EpubLinkActivation(url: url, input: input))
        return
      }

      let size = view.bounds.size
      guard size.width > 0, size.height > 0 else { return }
      let action = TapZoneHelper.action(
        normalizedX: tapLocation.x / size.width,
        normalizedY: tapLocation.y / size.height,
        tapZoneMode: tapZoneMode,
        tapZoneInversionMode: tapZoneInversionMode,
        readingDirection: isHorizontalScrollAxis ? .rtl : .vertical
      )
      guard let step = viewModel.pageTurnStep(for: action) else { return }
      navigateStep(offset: step, input: input)
    }

    private func navigateStep(offset: Int, input: ReaderNavigationAction) {
      let step = scrollExtent * CGFloat(tapScrollPercentage / 100)
      let currentOffset = currentScrollOffset
      // Vertical-rl advances toward smaller x (leftward).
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
        if offset > 0 {
          onEndReached(input)
        }
        return
      }
      viewModel.navigateToPage(chapterIndex: targetChapter, pageIndex: offset > 0 ? 0 : -1, input: input)
      reloadChapter(preservePosition: true)
    }

    private var scrollOrigin: EpubPositionOrigin = .layout

    func scrollViewWillBeginDragging(_ scrollView: UIScrollView) {
      scrollOrigin = .input
      viewModel.setControlsVisible(false)
    }

    func scrollViewDidScroll(_ scrollView: UIScrollView) {
      guard isContentReady else { return }
      selectionController.visibleRectDidChange()
      updateDocumentVisibleRect()
      if scrollView.isDragging || scrollView.isDecelerating {
        updatePageFromScroll(origin: scrollOrigin)
      }
      requestViewportLayoutIfNeeded()
    }

    func scrollViewWillEndDragging(
      _ scrollView: UIScrollView,
      withVelocity velocity: CGPoint,
      targetContentOffset: UnsafeMutablePointer<CGPoint>
    ) {
      guard isContentReady, case .navigation(let input) = scrollOrigin else { return }
      let currentOffset = currentScrollOffset
      let axisVelocity = isHorizontalScrollAxis ? velocity.x : velocity.y
      let startOverscroll = max(0, -currentOffset)
      let endOverscroll = max(0, currentOffset - maximumOffset)
      let pulledPastStart = startOverscroll >= 48 || (currentOffset <= 0 && axisVelocity > 0.8)
      let pulledPastEnd = endOverscroll >= 48 || (currentOffset >= maximumOffset - 1 && axisVelocity < -0.8)
      if isHorizontalScrollAxis {
        // Vertical-rl starts at the right edge (x = maximumOffset) and ends at x = 0.
        if pulledPastEnd {
          navigateChapter(offset: -1, input: input)
        } else if pulledPastStart {
          navigateChapter(offset: 1, input: input)
        }
      } else if pulledPastStart {
        navigateChapter(offset: -1, input: input)
      } else if pulledPastEnd {
        navigateChapter(offset: 1, input: input)
      }
    }

    func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
      if selectionController.isGestureActive { return false }
      guard gestureRecognizer === longPressRecognizer else { return true }
      let point = gestureRecognizer.location(in: documentView)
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
        selectionController.noteTouchBegan(at: touch.location(in: documentView))
      }
      // The scroll view's pan already requires the handle pans to fail; keep
      // the long-press recognizer off handle touches too.
      if gestureRecognizer !== tapRecognizer, touch.view is CoreTextSelectionHandleView {
        return false
      }
      return true
    }
  }
#endif
