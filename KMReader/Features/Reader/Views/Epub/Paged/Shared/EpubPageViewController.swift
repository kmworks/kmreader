#if os(iOS)
  import UIKit

  @MainActor
  final class EpubPageViewController: UIViewController {
    private let renderingEngine: EpubRenderingEngine
    private var configuration: EpubChapterConfiguration
    private var renderer: EpubPageRenderer?
    private(set) var navigationID = UUID()
    var navigationIsCurrent: ((UUID) -> Bool)?

    var isNavigationCurrent: Bool {
      navigationIsCurrent?(navigationID) == true
    }

    func acceptsNavigation(_ navigationID: UUID) -> Bool {
      self.navigationID == navigationID && navigationIsCurrent?(navigationID) == true
    }

    /// Where the chapter is meant to open, until it gets there: a page once it is
    /// shown, any other destination once the reader has landed on it. From then on
    /// the renderer keeps the reader's place across relayouts.
    private(set) var destination: EpubNavigationDestination?

    var awaitsFullExtent: Bool { destination?.requiresFullExtent == true }

    func prepareNavigation(id: UUID, destination: EpubNavigationDestination?) {
      guard navigationID != id else { return }
      restorationGeneration += 1
      navigationID = id
      if let destination {
        self.destination = destination
      } else {
        dropRequestedPosition()
      }
      renderer?.prepareNavigation()
    }

    /// A position inside the chapter belongs to the request that named it.
    private func dropRequestedPosition() {
      switch destination {
      case .fraction, .anchor: destination = .page(currentSubPageIndex)
      case .page, .lastPage, nil: break
      }
    }

    func prepareInteractiveDestination(_ destination: EpubNavigationDestination) {
      self.destination = destination
    }

    /// Holds the committed reading place right before a turn's first live preview
    /// scroll. Every hold is balanced by `releaseInteractivePreview(committed:)` on
    /// commit (interactive or programmatic landing) or cancel.
    private var isHoldingReadingPlace = false

    var isPreviewingInteractiveTurn: Bool { isHoldingReadingPlace }

    func beginInteractivePreview() {
      // A newer turn supersedes any in-flight cancellation restore.
      restorationGeneration += 1
      guard !isHoldingReadingPlace else { return }
      isHoldingReadingPlace = true
      renderer?.holdReadingPlace()
    }

    func releaseInteractivePreview(committed: Bool) {
      guard isHoldingReadingPlace else { return }
      isHoldingReadingPlace = false
      renderer?.releaseReadingPlace(capturing: committed)
    }

    /// Ends a cancelled preview by returning to the preserved place in the current
    /// layout. The restore owns `restorationGeneration`, so a late callback from a
    /// superseded turn applies neither the restored page nor the fallback.
    private var restorationGeneration = 0

    func cancelInteractivePreview(fallbackPage: Int, completion: @escaping () -> Void) {
      restorationGeneration += 1
      let generation = restorationGeneration
      releaseInteractivePreview(committed: false)
      destination = nil
      // Establish the fallback synchronously: if a relayout lands before the restore
      // replies, it prefers the preserved place and otherwise uses this index.
      currentSubPageIndex = fallbackPage
      refreshRunningLabels()
      guard let renderer else {
        completion()
        return
      }
      let layoutGeneration = renderer.layoutGeneration
      renderer.restoreReadingPlace(fallbackPage: fallbackPage) { [weak self] outcome in
        guard let self, self.restorationGeneration == generation,
          self.renderer?.layoutGeneration == layoutGeneration
        else {
          completion()
          return
        }
        switch outcome {
        case .restored(let page):
          self.scrollToPageIndex(page) { [weak self] in
            self?.reportRestoredLanding()
            completion()
          }
        case .pending:
          completion()
        case .unresolved:
          let clamped = max(0, min(fallbackPage, max(1, self.totalPagesInChapter) - 1))
          self.scrollToPageIndex(clamped) { [weak self] in
            self?.reportRestoredLanding()
            completion()
          }
        }
      }
    }

    /// Reports a restored place through the guarded landing path so the coordinator
    /// and view model follow the page actually shown.
    func reportRestoredLanding() {
      reportLanding()
    }

    func finishInteractiveNavigation(_ action: ReaderNavigationAction, in viewModel: EpubReaderViewModel) {
      restorationGeneration += 1
      releaseInteractivePreview(committed: true)
      viewModel.commitInteractiveNavigation(
        action, chapterIndex: chapterIndex, pageIndex: currentSubPageIndex, layout: layout,
        destination: destination ?? .page(currentSubPageIndex))
      if let request = viewModel.navigationRequest {
        prepareNavigation(id: request.id, destination: request.destination)
      } else {
        destination = nil
      }
    }

    func land(_ landing: EpubPageLanding, in viewModel: EpubReaderViewModel) {
      let accepted = viewModel.receiveLanding(landing)
      if accepted {
        releaseInteractivePreview(committed: true)
        destination = nil
      }
    }

    private func reportLanding(resolvedAnchor: EpubContentAnchor? = nil, anchorWasFound: Bool = true) {
      guard isNavigationCurrent, layout.pageCount != nil else { return }
      onPositionSettled?(
        EpubPageLanding(
          chapterIndex: chapterIndex, pageIndex: currentSubPageIndex,
          layout: layout, navigationID: navigationID, anchorWasFound: anchorWasFound, resolvedAnchor: resolvedAnchor
        ))
    }
    var currentSubPageIndex: Int
    var totalPagesInChapter: Int
    private var lastLayoutSize: CGSize = .zero
    private var onPageCountReady: ((Int) -> Void)?
    var onLinkTap: ((EpubLinkActivation) -> Void)?
    // The view model retains a link command until the resolved landing is acknowledged.
    var requiresFullExtentProvider: ((Int) -> Bool)?
    var pendingAnchorProvider: ((Int) -> EpubAnchorNavigation?)?
    var onPositionSettled: ((EpubPageLanding) -> Void)?
    var onPaginationReady: (() -> Void)?
    var onDocumentLoadFailed: ((Error, Int, URL?) -> Void)?
    var onChapterLoadFailed: (() -> Void)?
    var onUseWebView: (() -> Void)?
    // Fires when pagination re-runs on changed geometry (appearance or viewport
    // size), so page-index-keyed snapshots cached by the coordinator go stale.
    var onRepagination: (() -> Void)?
    var runningLabelsProvider: (() -> EpubRunningLabels)?
    var isTextSelectionHostActive: (() -> Bool)?
    var onTextSelectionActiveChange: ((Bool) -> Void)?

    var chapterIndex: Int { configuration.chapterIndex }
    private(set) var layout: EpubPageLayout = .loading
    var hasPaginated: Bool { layout.isContent }

    var isContentLoaded: Bool { renderer?.isContentLoaded ?? false }

    private var loadingIndicator: UIActivityIndicatorView?
    private var containerView: UIView?
    private var runningLabelsView: EpubRunningLabelsView?
    private var containerConstraints:
      (
        top: NSLayoutConstraint, leading: NSLayoutConstraint,
        trailing: NSLayoutConstraint, bottom: NSLayoutConstraint
      )?

    init(
      configuration: EpubChapterConfiguration,
      renderingEngine: EpubRenderingEngine,
      onPageCountReady: ((Int) -> Void)?
    ) {
      self.configuration = configuration
      self.destination = .page(configuration.subPageIndex)
      self.renderingEngine = renderingEngine
      self.currentSubPageIndex = configuration.subPageIndex
      self.totalPagesInChapter = configuration.totalPages
      self.onPageCountReady = onPageCountReady
      self.onLinkTap = nil
      super.init(nibName: nil, bundle: nil)
    }

    required init?(coder: NSCoder) {
      fatalError("init(coder:) has not been implemented")
    }

    deinit {
      NotificationCenter.default.removeObserver(self)
    }

    override func viewDidLoad() {
      super.viewDidLoad()
      setupRenderer()
      NotificationCenter.default.addObserver(
        self,
        selector: #selector(handleAppDidBecomeActive),
        name: UIApplication.didBecomeActiveNotification,
        object: nil
      )
      loadContentIfNeeded(force: true)
    }

    override func viewWillAppear(_ animated: Bool) {
      super.viewWillAppear(animated)
      // Pagination re-runs on size changes in viewDidLayoutSubviews; appearance
      // fires on every page turn.
    }

    override func viewDidDisappear(_ animated: Bool) {
      super.viewDidDisappear(animated)
      if view.window == nil { clearTextSelection() }
    }

    override func viewDidAppear(_ animated: Bool) {
      super.viewDidAppear(animated)
      let contentSize = renderer?.contentView.bounds.size ?? .zero
      if contentSize.width > 0 && contentSize.height > 0,
        contentSize != lastLayoutSize || renderer?.refreshesWhenAppearingWithSameGeometry == true
      {
        lastLayoutSize = contentSize
        onRepagination?()
        refreshDisplay()
      }
    }

    @objc private func handleAppDidBecomeActive() {
      refreshDisplay()
    }

    override func viewDidLayoutSubviews() {
      super.viewDidLayoutSubviews()
      // Resolve the nested renderer constraints before measuring its viewport.
      containerView?.layoutIfNeeded()
      let size = view.bounds.size
      let contentSize = renderer?.contentView.bounds.size ?? .zero
      guard size.width > 0, size.height > 0 else { return }

      if contentSize != lastLayoutSize {
        lastLayoutSize = contentSize
        if contentSize.width > 0 && contentSize.height > 0 {
          onRepagination?()
          refreshDisplay()
        }
      }
    }

    func configure(
      _ configuration: EpubChapterConfiguration,
      onPageCountReady: ((Int) -> Void)?
    ) {
      let shouldReload =
        configuration.chapterURL != self.configuration.chapterURL
        || configuration.chapterMediaType != self.configuration.chapterMediaType
        || configuration.rootURL != self.configuration.rootURL
        || configuration.mediaTypesByRelativePath != self.configuration.mediaTypesByRelativePath
      let appearanceChanged =
        configuration.preferences != self.configuration.preferences
        || configuration.theme != self.configuration.theme
        || configuration.containerInsets != self.configuration.containerInsets
        || configuration.contentCSS != self.configuration.contentCSS
        || configuration.readiumProperties != self.configuration.readiumProperties
        || configuration.publicationLanguage != self.configuration.publicationLanguage
        || configuration.publicationReadingProgression != self.configuration.publicationReadingProgression
        || configuration.useSafeArea != self.configuration.useSafeArea

      // Reset layout size when chapter changes to ensure proper size detection
      if configuration.chapterIndex != self.configuration.chapterIndex {
        lastLayoutSize = .zero
      }

      self.configuration = configuration
      totalPagesInChapter = configuration.totalPages
      self.onPageCountReady = onPageCountReady
      renderer?.configure(configuration)

      guard isViewLoaded else { return }
      if appearanceChanged {
        applyContainerInsets()
        onRepagination?()
      }

      applyTheme()
      refreshRunningLabels()
      if shouldReload || (appearanceChanged && renderer?.reloadsOnAppearanceChange == true) {
        loadContentIfNeeded(force: true)
      } else if appearanceChanged {
        applyPagination(scrollToPage: currentSubPageIndex)
      } else if layout.isContent {
        // A running pagination picks the page itself; the current index is the old layout's.
        scrollToPage(currentSubPageIndex)
      }
    }

    func refreshDisplay() {
      applyPagination(scrollToPage: currentSubPageIndex)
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
      configuration.useSafeArea ? view.safeAreaLayoutGuide.leadingAnchor : view.leadingAnchor
    }
    private var trailingAnchor: NSLayoutXAxisAnchor {
      configuration.useSafeArea ? view.safeAreaLayoutGuide.trailingAnchor : view.trailingAnchor
    }

    func forceEnsureContentLoaded() {
      loadContentIfNeeded(force: renderer?.forcesReloadWhenEnsured ?? false)
    }

    func makeBacksideSnapshotImage() -> UIImage? {
      guard isViewLoaded else { return nil }
      guard isContentLoaded else { return nil }
      // A mid-pagination capture would record the page while it is still hidden.
      guard let contentView = renderer?.contentView, contentView.alpha >= 0.1 else { return nil }
      // Forcing a commit from a detached controller can throw during UIKit's temporary-window move.
      guard view.window != nil else { return nil }
      view.layoutIfNeeded()
      renderer?.prepareForSnapshot()
      let bounds = view.bounds
      guard bounds.width > 1, bounds.height > 1 else { return nil }

      let format = UIGraphicsImageRendererFormat.preferred()
      format.opaque = false
      // Half scale: the backside is mirrored and only exposed while the curl is moving.
      format.scale = (view.window?.screen.scale ?? UIScreen.main.scale) / 2
      let renderer = UIGraphicsImageRenderer(bounds: bounds, format: format)
      return renderer.image { _ in
        // drawHierarchy goes through the render server, so WKWebView content is
        // captured reliably; layer.render can produce blank images offscreen.
        // Forcing a commit keeps the frame current when the view is fully
        // covered and its latest scroll has not been composited yet.
        view.drawHierarchy(in: bounds, afterScreenUpdates: true)
      }
    }

    private func setupContentContainer() -> UIView {
      view.backgroundColor = configuration.theme.uiColorBackground
      let container = OverflowHitForwardingView()
      container.backgroundColor = .clear
      view.addSubview(container)
      container.translatesAutoresizingMaskIntoConstraints = false

      let insets = configuration.containerInsets
      let top = container.topAnchor.constraint(equalTo: topAnchor, constant: insets.top)
      let leading = container.leadingAnchor.constraint(equalTo: leadingAnchor, constant: insets.left)
      let trailing = trailingAnchor.constraint(equalTo: container.trailingAnchor, constant: insets.right)
      let bottom = bottomAnchor.constraint(equalTo: container.bottomAnchor, constant: insets.bottom)
      containerConstraints = (top, leading, trailing, bottom)
      NSLayoutConstraint.activate([top, leading, trailing, bottom])
      containerView = container
      applyContainerInsets()

      let indicator = UIActivityIndicatorView(style: .medium)
      indicator.color = configuration.theme.uiColorText
      indicator.hidesWhenStopped = true
      indicator.translatesAutoresizingMaskIntoConstraints = false
      view.addSubview(indicator)
      NSLayoutConstraint.activate([
        indicator.centerXAnchor.constraint(equalTo: view.centerXAnchor),
        indicator.centerYAnchor.constraint(equalTo: view.centerYAnchor),
      ])
      loadingIndicator = indicator
      return container
    }

    private func setupRenderer() {
      let container = setupContentContainer()
      let renderer: EpubPageRenderer
      switch renderingEngine {
      case .webView:
        renderer = WebViewEpubPageRenderer(host: self, configuration: configuration)
      case .coreText:
        renderer = CoreTextEpubPageRenderer(host: self, configuration: configuration)
      }
      renderer.install(in: container)
      self.renderer = renderer

      runningLabelsView = EpubRunningLabelsView.install(in: view, container: container)
      refreshRunningLabels()
    }

    func refreshRunningLabels() {
      runningLabelsView?.apply(
        runningLabelsProvider?() ?? .hidden(tintColor: configuration.theme.uiColorText)
      )
    }

    private func applyTheme() {
      // Background fills entire view (including safe area)
      view.backgroundColor = configuration.theme.uiColorBackground
      containerView?.backgroundColor = .clear
      renderer?.applyTheme(configuration.theme)
      loadingIndicator?.color = configuration.theme.uiColorText

      // Update overlay label colors
    }

    private func applyContainerInsets() {
      guard let containerConstraints else { return }
      let insets = configuration.containerInsets
      containerConstraints.top.constant = insets.top
      containerConstraints.leading.constant = insets.left
      containerConstraints.trailing.constant = insets.right
      containerConstraints.bottom.constant = insets.bottom
      view.layoutIfNeeded()
    }

    private func loadContentIfNeeded(force: Bool) {
      renderer?.loadIfNeeded(force: force)
    }

    private func applyPagination(scrollToPage pageIndex: Int) {
      guard isViewLoaded else { return }
      renderer?.applyPagination(scrollToPage: pageIndex)
    }

    private func scrollToPage(_ pageIndex: Int, completion: (() -> Void)? = nil) {
      renderer?.scrollToPage(pageIndex, completion: completion)
    }

    func scrollToPageIndex(_ pageIndex: Int, completion: (() -> Void)? = nil) {
      if pageIndex != currentSubPageIndex { clearTextSelection() }
      showPage(pageIndex)
      if isContentLoaded {
        scrollToPage(pageIndex, completion: completion)
      } else {
        completion?()
      }
    }

    private func showPage(_ pageIndex: Int) {
      currentSubPageIndex = pageIndex
      if !awaitsFullExtent { destination = layout.isContent ? nil : .page(pageIndex) }
      refreshRunningLabels()
    }

    // Unlike scrollToPageIndex, the completion fires only after the target page has
    // painted, so transitions that sample the live view can start safely.
    func scrollToPageIndexAndSettle(_ pageIndex: Int, completion: @escaping () -> Void) {
      if pageIndex != currentSubPageIndex { clearTextSelection() }
      showPage(pageIndex)
      renderer?.scrollToPageAndSettle(pageIndex, completion: completion)
    }

    func handleLinkTap(at point: CGPoint, input: ReaderNavigationAction) -> Bool {
      renderer?.handleLinkTap(at: point, in: view, input: input) ?? false
    }

    func requestImageTarget(at point: CGPoint, completion: @escaping (EpubImageTarget?) -> Void) {
      guard let renderer, isContentLoaded else {
        completion(nil)
        return
      }
      renderer.requestImageTarget(at: point, in: view, completion: completion)
    }

    var textSelectionHandlePans: [UIPanGestureRecognizer] {
      renderer?.textSelectionHandlePans ?? []
    }

    var isTextSelectionGestureActive: Bool {
      renderer?.isTextSelectionGestureActive ?? false
    }

    private var canInteractWithTextSelection: Bool {
      isContentLoaded && layout.isContent && (isTextSelectionHostActive?() ?? true)
    }

    func noteTextSelectionTouchBegan(at point: CGPoint) {
      renderer?.noteTextSelectionTouchBegan(at: point, in: view)
    }

    func canBeginTextSelection(at point: CGPoint) -> Bool {
      guard canInteractWithTextSelection, let renderer else { return false }
      return renderer.canBeginTextSelection(at: point, in: view)
    }

    @discardableResult
    func beginTextSelection(at point: CGPoint) -> Bool {
      guard canInteractWithTextSelection, let renderer else { return false }
      return renderer.beginTextSelection(at: point, in: view)
    }

    func updateTextSelection(at point: CGPoint) {
      renderer?.updateTextSelection(at: point, in: view)
    }

    func endTextSelectionGesture() {
      renderer?.endTextSelectionGesture()
    }

    func handleTextSelectionTap(at point: CGPoint) -> Bool {
      guard let renderer else { return false }
      return renderer.handleTextSelectionTap(at: point, in: view)
    }

    func clearTextSelection() {
      renderer?.clearTextSelection()
    }

    func rendererTextSelectionDidChangeActive(_ active: Bool) {
      onTextSelectionActiveChange?(active)
    }

    func rendererWillPaginate() {
      clearTextSelection()
      layout = .loading
    }

    func rendererPendingOrCurrentPageIndex() -> Int {
      destination?.estimatedPageIndex(pageCount: totalPagesInChapter) ?? currentSubPageIndex
    }

    func rendererSetPendingPageIndex(_ pageIndex: Int) {
      if !awaitsFullExtent { destination = .page(pageIndex) }
    }

    func rendererDidFail() {
      clearTextSelection()
      layout = .failed
      totalPagesInChapter = 1
      currentSubPageIndex = 0
      refreshRunningLabels()
      onChapterLoadFailed?()
      reportLanding()
      onPaginationReady?()
    }

    /// `placePageIndex` is the page that holds the reader's place in the new layout.
    func rendererDidFinishPagination(_ pageCount: Int, placePageIndex: Int? = nil) {
      guard let renderer else { return }
      let requestID = navigationID
      let generation = renderer.layoutGeneration
      layout = .content(pageCount: max(1, pageCount))
      totalPagesInChapter = max(1, pageCount)
      if isNavigationCurrent { onPageCountReady?(totalPagesInChapter) }
      let pageIndex =
        destination?.pageIndex(pageCount: totalPagesInChapter)
        ?? max(0, min(placePageIndex ?? currentSubPageIndex, totalPagesInChapter - 1))
      // Page numbers of the old layout end here, before the scroll settles.
      showPage(pageIndex)
      renderer.scrollToPageAndSettle(pageIndex) { [weak self] in
        guard let self, self.navigationID == requestID,
          self.renderer?.layoutGeneration == generation
        else { return }
        self.reportLanding()
        self.applyPendingAnchor()
        self.onPaginationReady?()
      }
    }

    func applyPendingAnchor() {
      guard hasPaginated, let anchor = pendingAnchorProvider?(chapterIndex), anchor.id == navigationID else { return }
      let requestID = navigationID
      let generation = renderer?.layoutGeneration
      scrollToAnchor(anchor.anchor) { [weak self] page in
        guard let self, acceptsNavigation(requestID), renderer?.layoutGeneration == generation else { return }
        if let page {
          commitAnchorLanding(page: page, anchor: anchor.anchor)
        } else {
          scrollToPageIndex(0) { [weak self] in
            guard let self, acceptsNavigation(requestID), renderer?.layoutGeneration == generation else { return }
            commitAnchorLanding(page: 0, anchor: anchor.anchor, anchorWasFound: false)
          }
        }
      }
    }

    private func commitAnchorLanding(page: Int, anchor: EpubContentAnchor, anchorWasFound: Bool = true) {
      guard isNavigationCurrent, page >= 0, page < totalPagesInChapter else { return }
      currentSubPageIndex = page
      destination = nil
      refreshRunningLabels()
      reportLanding(resolvedAnchor: anchor, anchorWasFound: anchorWasFound)
    }

    func scrollToAnchor(_ anchor: EpubContentAnchor, completion: @escaping (Int?) -> Void) {
      renderer?.scrollToAnchor(anchor, completion: completion) ?? completion(nil)
    }

    func rendererStartLoading() {
      loadingIndicator?.startAnimating()
    }

    func rendererStopLoading() {
      loadingIndicator?.stopAnimating()
    }
  }
#endif
