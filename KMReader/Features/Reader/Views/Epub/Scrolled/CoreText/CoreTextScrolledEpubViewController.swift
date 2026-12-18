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
    private var onEndReached: () -> Void
    private var tapZoneMode: TapZoneMode
    private var tapZoneInversionMode: TapZoneInversionMode

    private var scrollView: UIScrollView!
    private var documentView: CoreTextContinuousDocumentView!
    private var document: BrowserScrollDocument?
    private var linkRegions: LinkInteractionRegionSet?
    private var loadingIndicator: UIActivityIndicatorView?
    private var errorView: CoreTextChapterErrorView?
    private var longPressRecognizer: UILongPressGestureRecognizer?
    private let selectionController = CoreTextTextSelectionController()

    private var layoutTask: Task<Void, Never>?
    private var layoutOperation: CoreTextEpubLayoutOperation?
    private var layoutGeneration = 0
    private var navigationID = UUID()
    private var currentChapterIndex: Int
    private var currentPageIndex: Int
    private var restoreProgression: Double?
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
      onEndReached: @escaping () -> Void,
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
      layoutOperation = nil
    }

    private var theme: ReaderTheme {
      preferences.resolvedTheme(for: colorScheme)
    }

    private var viewportHeight: CGFloat {
      max(1, scrollView?.bounds.height ?? 1)
    }

    private var maximumOffset: CGFloat {
      guard let document else { return 0 }
      return max(0, document.contentSize.height - viewportHeight)
    }

    override func viewDidLoad() {
      super.viewDidLoad()
      view.backgroundColor = theme.uiColorBackground
      selectionController.onActiveChange = { [weak self] active in
        if active { self?.viewModel.setControlsVisible(false) }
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
      onEndReached: @escaping () -> Void,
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
      documentView.backgroundColor = theme.uiColorBackground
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
      scrollView = UIScrollView(frame: .zero)
      scrollView.delegate = self
      scrollView.alwaysBounceVertical = true
      scrollView.showsVerticalScrollIndicator = false
      scrollView.showsHorizontalScrollIndicator = false
      scrollView.contentInsetAdjustmentBehavior = .never
      scrollView.backgroundColor = .clear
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
      documentView.backgroundColor = theme.uiColorBackground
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
      let tapRecognizer = UITapGestureRecognizer(target: self, action: #selector(handleTap(_:)))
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
      documentView.document = nil
      documentView.frame = .zero
      let errorView = CoreTextChapterErrorView(
        message: CoreTextEpubError.message(for: error), theme: theme,
        onUseWebView: { [weak viewModel] in viewModel?.useWebViewForSession() })
      let viewportSize = scrollView.bounds.size
      errorView.frame = CGRect(origin: .zero, size: viewportSize)
      scrollView.addSubview(errorView)
      scrollView.contentSize = viewportSize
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
    }

    private func reloadChapter(preservePosition: Bool = false) {
      selectionController.clearSelection()
      layoutGeneration += 1
      let generation = layoutGeneration
      layoutTask?.cancel()
      layoutOperation?.cancel()
      layoutTask = nil
      layoutOperation = nil
      documentView?.searchRange = nil
      document = nil
      linkRegions = nil
      showLoading()

      let chapterIndex = max(
        0, min(viewModel.targetChapterIndex ?? viewModel.currentChapterIndex, viewModel.chapterCount - 1))
      navigationID = viewModel.navigationID
      currentChapterIndex = chapterIndex
      currentPageIndex = max(0, viewModel.targetPageIndex ?? viewModel.currentPageIndex)
      restoreProgression = viewModel.requestedProgression(for: chapterIndex)
      if restoreProgression == nil && preservePosition && viewModel.targetPageIndex == nil {
        let pageCount = viewModel.chapterPageCount(at: chapterIndex) ?? 0
        if pageCount > 0 {
          restoreProgression = Double(currentPageIndex) / Double(pageCount)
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
          let operation = try CoreTextEpubLayoutOperation(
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
          let scrollDocument = try operation.makeContinuousDocument()
          guard generation == self.layoutGeneration else { return }
          guard scrollDocument.contentSize.height > 0 else {
            throw AppErrorType.noRenderablePages
          }
          self.document = scrollDocument
          self.linkRegions = scrollDocument.interactionRegions(spineIndex: chapterIndex)
          self.layoutOperation = nil
          self.installInitialDocument()
        } catch {
          guard generation == self.layoutGeneration else { return }
          if case HTMLLayoutError.cancelled = error { return }
          if error is CancellationError { return }
          self.showChapterError(error)
        }
      }
    }

    private func installInitialDocument() {
      guard let document else { return }
      documentView.document = document
      selectionController.bind(
        contentView: documentView,
        displayList: document.displayList,
        sourceText: document.sourceText,
        scrollView: scrollView
      )
      documentView.frame = CGRect(origin: .zero, size: document.contentSize)
      scrollView.contentSize = document.contentSize
      scrollView.contentOffset = .zero

      let pageCount = currentPageCount
      viewModel.updateChapterPageCount(pageCount, for: currentChapterIndex)
      let requestedPage: Int
      if viewModel.targetPageIndex == -1 {
        requestedPage = pageCount - 1
      } else if let progression = viewModel.requestedProgression(for: currentChapterIndex) {
        requestedPage = Int(floor(Double(pageCount) * progression))
      } else if let targetPage = viewModel.targetPageIndex {
        requestedPage = targetPage
      } else if let progression = restoreProgression {
        requestedPage = Int(floor(Double(pageCount) * progression))
      } else {
        requestedPage = currentPageIndex
      }
      restoreProgression = nil
      if !navigateToPendingAnchor() {
        scrollToPage(at: max(0, min(pageCount - 1, requestedPage)), animated: false)
      }
      showContent()
    }

    private var scrollPagination: EpubScrollPagination {
      EpubScrollPagination(contentHeight: document?.contentSize.height ?? 0, viewportHeight: viewportHeight)
    }

    private var currentPageCount: Int {
      scrollPagination.pageCount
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
      if navigateToPendingAnchor() { return }
      guard document != nil, let targetPage = viewModel.targetPageIndex else { return }
      let pageIndex = targetPage < 0 ? currentPageCount - 1 : max(0, min(targetPage, currentPageCount - 1))
      if pageIndex != currentPageIndex {
        scrollToPage(at: pageIndex, animated: animateTapTurns)
      } else {
        updatePageFromScroll()
      }
    }

    private func navigateToPendingAnchor() -> Bool {
      guard let document, let anchor = viewModel.pendingAnchorNavigation(for: currentChapterIndex)?.anchor else {
        return false
      }
      let range = CoreTextEpubAnchorResolver.range(
        for: anchor, sourceText: document.sourceText, anchors: document.anchorOffsets)
      if case .text = anchor { documentView.searchRange = range } else { documentView.searchRange = nil }
      let rect = range.flatMap { document.displayList.selectionRects(for: $0).first }
      let offset = rect?.minY ?? 0
      scrollView.setContentOffset(CGPoint(x: 0, y: min(maximumOffset, max(0, offset))), animated: false)
      updatePageFromScroll(resolvedAnchor: anchor, anchorWasFound: rect != nil)
      return true
    }

    private func scrollToPage(at pageIndex: Int, animated: Bool) {
      let targetOffset = scrollPagination.offset(for: pageIndex)
      scrollToOffset(targetOffset, animated: animated)
    }

    private func scrollToOffset(_ offset: CGFloat, animated: Bool) {
      let target = min(maximumOffset, max(0, offset))
      if animated {
        UIView.animate(withDuration: 0.3, delay: 0, options: [.allowUserInteraction, .beginFromCurrentState]) {
          self.scrollView.setContentOffset(CGPoint(x: 0, y: target), animated: false)
        } completion: { [weak self] _ in
          self?.updatePageFromScroll()
        }
      } else {
        scrollView.setContentOffset(CGPoint(x: 0, y: target), animated: false)
        updatePageFromScroll()
      }
    }

    private func updatePageFromScroll(resolvedAnchor: EpubContentAnchor? = nil, anchorWasFound: Bool = true) {
      guard navigationID == viewModel.navigationID else { return }
      let pageIndex = scrollPagination.pageIndex(at: scrollView.contentOffset.y)
      currentPageIndex = pageIndex
      refreshRunningLabels()
      viewModel.commitPosition(
        EpubPageLanding(
          chapterIndex: currentChapterIndex, pageIndex: pageIndex,
          layout: errorView != nil ? .failed : .content(pageCount: currentPageCount), navigationID: navigationID,
          anchorWasFound: anchorWasFound, resolvedAnchor: resolvedAnchor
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

    @objc private func handleTap(_ recognizer: UITapGestureRecognizer) {
      guard isContentReady else { return }
      if selectionController.handleTap(at: recognizer.location(in: documentView)) { return }
      let tapLocation = recognizer.location(in: view)
      if let linkRegions,
        let region = linkRegions.hitTest(recognizer.location(in: documentView)),
        let chapterURL = viewModel.chapterURL(at: currentChapterIndex),
        let url = URL(string: region.href, relativeTo: chapterURL)
      {
        viewModel.navigateToURL(url)
        return
      }

      let size = view.bounds.size
      guard size.width > 0, size.height > 0 else { return }
      let action = TapZoneHelper.action(
        normalizedX: tapLocation.x / size.width,
        normalizedY: tapLocation.y / size.height,
        tapZoneMode: tapZoneMode,
        tapZoneInversionMode: tapZoneInversionMode,
        readingDirection: .vertical
      )
      guard let step = viewModel.pageTurnStep(for: action) else { return }
      navigateStep(offset: step)
    }

    private func navigateStep(offset: Int) {
      let step = viewportHeight * CGFloat(tapScrollPercentage / 100)
      let currentOffset = scrollView.contentOffset.y
      if offset > 0, currentOffset >= maximumOffset - 1 {
        navigateChapter(offset: 1)
        return
      }
      if offset < 0, currentOffset <= 1 {
        navigateChapter(offset: -1)
        return
      }
      scrollToOffset(currentOffset + step * CGFloat(offset), animated: animateTapTurns)
    }

    private func navigateChapter(offset: Int) {
      let targetChapter = currentChapterIndex + offset
      guard viewModel.chapterCount > targetChapter, targetChapter >= 0 else {
        if offset > 0 {
          onEndReached()
        }
        return
      }
      viewModel.navigateToPage(chapterIndex: targetChapter, pageIndex: offset > 0 ? 0 : -1)
      reloadChapter(preservePosition: true)
    }

    func scrollViewWillBeginDragging(_ scrollView: UIScrollView) {
      viewModel.setControlsVisible(false)
    }

    func scrollViewDidScroll(_ scrollView: UIScrollView) {
      guard isContentReady else { return }
      selectionController.visibleRectDidChange()
      updatePageFromScroll()
    }

    func scrollViewWillEndDragging(
      _ scrollView: UIScrollView,
      withVelocity velocity: CGPoint,
      targetContentOffset: UnsafeMutablePointer<CGPoint>
    ) {
      guard isContentReady else { return }
      let currentOffset = scrollView.contentOffset.y
      let topOverscroll = max(0, -currentOffset)
      let bottomOverscroll = max(0, currentOffset - maximumOffset)
      if topOverscroll >= 48 || (currentOffset <= 0 && velocity.y > 0.8) {
        navigateChapter(offset: -1)
      } else if bottomOverscroll >= 48 || (currentOffset >= maximumOffset - 1 && velocity.y < -0.8) {
        navigateChapter(offset: 1)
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
      if gestureRecognizer === longPressRecognizer {
        selectionController.noteTouchBegan(at: touch.location(in: documentView))
      }
      return true
    }
  }
#endif
