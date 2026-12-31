//
// ScrolledEpubViewController.swift
//
//

#if os(iOS)
  import SwiftUI
  import UIKit
  import WebKit

  /// A view controller that displays a single EPUB chapter as one continuously scrolling document.
  @MainActor
  final class ScrolledEpubViewController: UIViewController, WKNavigationDelegate, WKScriptMessageHandler,
    UIScrollViewDelegate, UIGestureRecognizerDelegate
  {
    private enum BoundaryDirection {
      case previousChapter
      case nextChapter
    }

    private var webView: EpubWebView!
    private var chapterIndex: Int
    private var currentSubPageIndex: Int = 0
    private var totalPagesInChapter: Int = 1
    private var containerInsets: UIEdgeInsets
    private var tapScrollPercentage: Double
    private var animateTapTurns: Bool
    private var theme: ReaderTheme
    private var contentCSS: String
    private var readiumProperties: [String: String?]
    private var publicationLanguage: String?
    private var publicationReadingProgression: WebPubReadingProgression?
    private var detectedVerticalLayout = false
    private var chapterURL: URL?
    private var chapterMediaType: String?
    private var rootURL: URL?
    private var mediaTypesByRelativePath: [String: String]
    private var lastLayoutSize: CGSize = .zero
    private var isContentLoaded = false
    private var pendingDestination: EpubNavigationDestination?
    private var readyToken: Int = 0
    /// Reported by the document: vertical text reads sideways, from the right edge.
    private var scrollsSideways = false {
      didSet {
        if scrollsSideways != oldValue { applyBounceAxis() }
      }
    }
    private var lastKnownDocumentScrollOffset: CGFloat = 0
    private var lastKnownDocumentContentExtent: CGFloat = 0
    private var lastKnownDocumentViewportExtent: CGFloat = 0

    private var useSafeArea: Bool

    // Chapter navigation
    private var totalChapters: Int = 1
    var onChapterNavigationNeeded: ((Int, ReaderNavigationAction) -> Void)?
    var navigationID = UUID()
    private var paginationNavigationID = UUID()
    private var renderedNavigationID = UUID()
    var onPageDidChange: ((EpubPageLanding) -> Void)?
    var onPageCountReady: ((Int, Int, UUID) -> Void)?
    /// Registers in-book links before asynchronous navigation begins.
    var onDocumentLoadFailed: ((Error, Int, URL?) -> Void)?
    var onLinkTap: ((EpubLinkActivation) -> Void)?
    /// Opens the full-screen viewer for a long-pressed page image.
    var onViewImage: ((EpubImageTarget) -> Void)?
    /// Exposes the current link command without consuming it.
    var requiresFullExtentProvider: ((Int) -> Bool)?
    var pendingAnchorProvider: ((Int) -> EpubAnchorNavigation?)?

    private var paginationLayout: WebPubPaginationLayout {
      WebPubPaginationLayout.resolve(
        language: publicationLanguage,
        readingProgression: publicationReadingProgression,
        forceVertical: detectedVerticalLayout
      )
    }

    var currentChapterIndex: Int { chapterIndex }
    var currentPageIndex: Int { currentSubPageIndex }

    private let epubResourceSchemeHandler = EpubResourceSchemeHandler()

    private var containerView: UIView?
    private var containerConstraints:
      (
        top: NSLayoutConstraint, leading: NSLayoutConstraint,
        trailing: NSLayoutConstraint, bottom: NSLayoutConstraint
      )?

    // Overlay labels
    private var topBoundaryIndicatorView: UIVisualEffectView?
    private var bottomBoundaryIndicatorView: UIVisualEffectView?
    private var topBoundaryIconView: UIImageView?
    private var bottomBoundaryIconView: UIImageView?
    private var boundaryHintHideWorkItem: DispatchWorkItem?

    private var loadingIndicator: UIActivityIndicatorView?
    private var runningLabelsView: EpubRunningLabelsView?

    // Tap gesture handling
    let viewModel: EpubReaderViewModel
    var onEndReached: ((ReaderNavigationAction) -> Void)?
    private var tapGestureRecognizer: UITapGestureRecognizer?
    private var longPressGestureRecognizer: UILongPressGestureRecognizer?
    private var prefetchedImageTarget: EpubImageTarget?
    private var imageHitPrefetchToken = UUID()
    private var isBoundaryTransitionInFlight = false
    private var boundaryReadyDirection: BoundaryDirection?
    private let documentBoundaryTolerance: CGFloat = 4
    private let boundaryOverscrollThreshold: CGFloat = 48
    private let boundaryHintDuration: TimeInterval = 0.6
    private let boundaryTransitionDelay: TimeInterval = 0.14

    init(
      viewModel: EpubReaderViewModel,
      chapterURL: URL?,
      chapterMediaType: String?,
      rootURL: URL?,
      mediaTypesByRelativePath: [String: String],
      containerInsets: UIEdgeInsets,
      tapScrollPercentage: Double,
      animateTapTurns: Bool,
      theme: ReaderTheme,
      contentCSS: String,
      readiumProperties: [String: String?],
      publicationLanguage: String?,
      publicationReadingProgression: WebPubReadingProgression?,
      chapterIndex: Int,
      initialSubPageIndex: Int,
      destination: EpubNavigationDestination?,
      totalChapters: Int,
      useSafeArea: Bool
    ) {
      self.chapterURL = chapterURL
      self.chapterMediaType = chapterMediaType
      self.rootURL = rootURL
      self.mediaTypesByRelativePath = mediaTypesByRelativePath
      self.containerInsets = containerInsets
      self.tapScrollPercentage = Self.normalizedTapScrollPercentage(tapScrollPercentage)
      self.animateTapTurns = animateTapTurns
      self.theme = theme
      self.contentCSS = contentCSS
      self.readiumProperties = readiumProperties
      self.publicationLanguage = publicationLanguage
      self.publicationReadingProgression = publicationReadingProgression
      self.chapterIndex = chapterIndex
      self.currentSubPageIndex = max(0, initialSubPageIndex)
      self.pendingDestination = destination
      self.totalChapters = totalChapters
      self.useSafeArea = useSafeArea
      self.viewModel = viewModel
      super.init(nibName: nil, bundle: nil)
    }

    required init?(coder: NSCoder) {
      fatalError("init(coder:) has not been implemented")
    }

    override func viewDidLoad() {
      super.viewDidLoad()
      setupWebView()
      setupTapGesture()
      NotificationCenter.default.addObserver(
        self,
        selector: #selector(handleAppDidBecomeActive),
        name: UIApplication.didBecomeActiveNotification,
        object: nil
      )
      loadContentIfNeeded(force: true)
    }

    deinit {
      NotificationCenter.default.removeObserver(self)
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
      useSafeArea ? view.safeAreaLayoutGuide.leadingAnchor : view.leadingAnchor
    }
    private var trailingAnchor: NSLayoutXAxisAnchor {
      useSafeArea ? view.safeAreaLayoutGuide.trailingAnchor : view.trailingAnchor
    }

    private func setupWebView() {
      let config = WKWebViewConfiguration()
      epubResourceSchemeHandler.configure(rootURL: rootURL, mediaTypesByRelativePath: mediaTypesByRelativePath)
      config.registerEpubResourceSchemeHandler(epubResourceSchemeHandler)
      config.defaultWebpagePreferences.preferredContentMode = .mobile
      let controller = WKUserContentController()
      // Use weak wrapper to avoid retain cycle
      controller.add(WeakWKScriptMessageHandler(delegate: self), name: "readerBridge")
      config.userContentController = controller

      // Set background to fill entire view (including safe area)
      view.backgroundColor = theme.uiColorBackground

      let container = UIView()
      container.backgroundColor = .clear
      view.addSubview(container)
      container.translatesAutoresizingMaskIntoConstraints = false

      // Container respects safe area (or view edges based on policy), with additional label spacing
      let top = container.topAnchor.constraint(equalTo: topAnchor, constant: containerInsets.top)
      let leading = container.leadingAnchor.constraint(equalTo: leadingAnchor, constant: containerInsets.left)
      let trailing = trailingAnchor.constraint(equalTo: container.trailingAnchor, constant: containerInsets.right)
      let bottom = bottomAnchor.constraint(equalTo: container.bottomAnchor, constant: containerInsets.bottom)
      containerConstraints = (top, leading, trailing, bottom)
      NSLayoutConstraint.activate([top, leading, trailing, bottom])
      containerView = container

      runningLabelsView = EpubRunningLabelsView.install(in: view, container: container)
      refreshRunningLabels()

      applyContainerInsets()

      webView = EpubWebView(frame: .zero, configuration: config)
      webView.navigationDelegate = self
      webView.scrollView.delegate = self
      refreshDocumentStartUserScript()
      webView.scrollView.isScrollEnabled = true
      webView.scrollView.bounces = true
      webView.scrollView.showsHorizontalScrollIndicator = false
      webView.scrollView.showsVerticalScrollIndicator = false
      webView.scrollView.contentInsetAdjustmentBehavior = .never
      webView.scrollView.isPagingEnabled = false
      webView.isOpaque = false
      webView.alpha = 0
      applyBounceAxis()

      applyTheme()

      container.addSubview(webView)
      webView.translatesAutoresizingMaskIntoConstraints = false
      NSLayoutConstraint.activate([
        webView.leadingAnchor.constraint(equalTo: container.leadingAnchor),
        webView.trailingAnchor.constraint(equalTo: container.trailingAnchor),
        webView.topAnchor.constraint(equalTo: container.topAnchor),
        webView.bottomAnchor.constraint(equalTo: container.bottomAnchor),
      ])

      let indicator = UIActivityIndicatorView(style: .medium)
      indicator.hidesWhenStopped = true
      indicator.translatesAutoresizingMaskIntoConstraints = false
      view.addSubview(indicator)
      NSLayoutConstraint.activate([
        indicator.centerXAnchor.constraint(equalTo: view.centerXAnchor),
        indicator.centerYAnchor.constraint(equalTo: view.centerYAnchor),
      ])
      self.loadingIndicator = indicator
    }

    private func setupTapGesture() {
      let tapRecognizer = WebPubTapGestureRecognizer(target: self, action: #selector(handleTap(_:)))
      tapRecognizer.delegate = self
      tapRecognizer.cancelsTouchesInView = false
      view.addGestureRecognizer(tapRecognizer)
      self.tapGestureRecognizer = tapRecognizer
      tapRecognizer.require(toFail: webView.scrollView.panGestureRecognizer)

      let longPressRecognizer = UILongPressGestureRecognizer(target: self, action: #selector(handleLongPress(_:)))
      longPressRecognizer.delegate = self
      // Cancel the web touch once an image long-press begins so releasing over
      // a linked plate cannot activate the link underneath.
      longPressRecognizer.cancelsTouchesInView = true
      tapRecognizer.require(toFail: longPressRecognizer)
      view.addGestureRecognizer(longPressRecognizer)
      self.longPressGestureRecognizer = longPressRecognizer
      tapRecognizer.onTouchBegan = { [weak self] point in
        self?.prefetchImageTarget(at: point)
      }
    }

    private func prefetchImageTarget(at point: CGPoint) {
      let token = UUID()
      imageHitPrefetchToken = token
      prefetchedImageTarget = nil
      guard isContentLoaded else { return }
      WebPubImageHitTest.target(
        in: webView,
        at: webView.convert(point, from: view),
        chapterIndex: chapterIndex,
        chapterURL: chapterURL,
        rootURL: rootURL
      ) { [weak self] target in
        guard let self, self.imageHitPrefetchToken == token else { return }
        self.prefetchedImageTarget = target
      }
    }

    @objc private func handleTap(_ recognizer: WebPubTapGestureRecognizer) {
      let location = recognizer.location(in: view)
      let size = view.bounds.size
      guard size.width > 0, size.height > 0 else { return }

      let normalizedX = location.x / size.width
      let normalizedY = location.y / size.height

      let action = TapZoneHelper.action(
        normalizedX: normalizedX,
        normalizedY: normalizedY,
        tapZoneMode: AppConfig.epubTapZoneMode,
        tapZoneInversionMode: AppConfig.epubTapZoneInversionMode,
        readingDirection: tapReadingDirection()
      )

      recognizer.performIfNotLink { [weak self] input in
        guard let self, let step = self.viewModel.pageTurnStep(for: action) else { return }
        if step > 0 {
          self.scrollToNextPage(input)
        } else {
          self.scrollToPreviousPage(input)
        }
      }
    }

    @objc private func handleLongPress(_ recognizer: UILongPressGestureRecognizer) {
      guard recognizer.state == .began, let target = prefetchedImageTarget else { return }
      HapticFeedback.light()
      onViewImage?(target)
    }

    private func tapReadingDirection() -> ReadingDirection {
      scrollsSideways ? .rtl : .vertical
    }

    private func applyBounceAxis() {
      webView.scrollView.alwaysBounceVertical = !scrollsSideways
      webView.scrollView.alwaysBounceHorizontal = scrollsSideways
    }

    // Native offsets along the reading axis, counted from the start of the chapter.
    private var maximumScrollOffset: CGFloat {
      let content = webView.scrollView.contentSize
      let viewport = webView.bounds.size
      return max(0, scrollsSideways ? content.width - viewport.width : content.height - viewport.height)
    }

    private var currentScrollOffset: CGFloat {
      let point = webView.scrollView.contentOffset
      return scrollsSideways ? maximumScrollOffset - point.x : point.y
    }

    private func contentOffset(for scrollOffset: CGFloat) -> CGPoint {
      scrollsSideways ? CGPoint(x: maximumScrollOffset - scrollOffset, y: 0) : CGPoint(x: 0, y: scrollOffset)
    }

    private var tapScrollStep: CGFloat {
      let viewport = webView.bounds.size
      return (scrollsSideways ? viewport.width : viewport.height) * CGFloat(tapScrollPercentage / 100.0)
    }

    private func scrollToPreviousPage(_ input: ReaderNavigationAction) {
      guard isContentLoaded else { return }
      let step = tapScrollStep
      guard step > 0 else { return }
      let currentOffset = currentScrollOffset
      if currentOffset <= 1 {
        if chapterIndex > 0 {
          onChapterNavigationNeeded?(chapterIndex - 1, input)
        }
        return
      }
      scrollToOffset(currentOffset - step, input: input)
    }

    private func scrollToNextPage(_ input: ReaderNavigationAction) {
      guard isContentLoaded else { return }
      let step = tapScrollStep
      guard step > 0 else { return }
      let currentOffset = currentScrollOffset
      if currentOffset >= maximumScrollOffset - 1 {
        if chapterIndex < totalChapters - 1 {
          onChapterNavigationNeeded?(chapterIndex + 1, input)
        } else {
          onEndReached?(input)
        }
        return
      }
      scrollToOffset(currentOffset + step, input: input)
    }

    private func applyTheme() {
      view.backgroundColor = theme.uiColorBackground
      containerView?.backgroundColor = .clear
      if webView != nil {
        webView.backgroundColor = theme.uiColorBackground
        webView.scrollView.backgroundColor = .clear
      }
      loadingIndicator?.color = theme.uiColorText

      // Update overlay label colors
      topBoundaryIconView?.tintColor = theme.uiColorText.withAlphaComponent(0.9)
      bottomBoundaryIconView?.tintColor = theme.uiColorText.withAlphaComponent(0.9)
    }

    private func applyContainerInsets() {
      guard let containerConstraints else { return }
      containerConstraints.top.constant = containerInsets.top
      containerConstraints.leading.constant = containerInsets.left
      containerConstraints.trailing.constant = containerInsets.right
      containerConstraints.bottom.constant = containerInsets.bottom
      view.layoutIfNeeded()
    }

    func configure(
      chapterURL: URL?,
      chapterMediaType: String?,
      rootURL: URL?,
      mediaTypesByRelativePath: [String: String],
      containerInsets: UIEdgeInsets,
      tapScrollPercentage: Double,
      animateTapTurns: Bool,
      theme: ReaderTheme,
      contentCSS: String,
      readiumProperties: [String: String?],
      publicationLanguage: String?,
      publicationReadingProgression: WebPubReadingProgression?,
      chapterIndex: Int,
      navigationID: UUID,
      navigationRequest: EpubNavigationRequest?,
      totalChapters: Int,
      useSafeArea: Bool
    ) {
      let shouldReload =
        chapterURL != self.chapterURL
        || chapterMediaType != self.chapterMediaType
        || rootURL != self.rootURL
        || mediaTypesByRelativePath != self.mediaTypesByRelativePath
      let normalizedTapScrollPercentage = Self.normalizedTapScrollPercentage(tapScrollPercentage)
      let appearanceChanged =
        theme != self.theme
        || containerInsets != self.containerInsets
        || normalizedTapScrollPercentage != self.tapScrollPercentage
        || animateTapTurns != self.animateTapTurns
        || contentCSS != self.contentCSS
        || readiumProperties != self.readiumProperties
        || publicationLanguage != self.publicationLanguage
        || publicationReadingProgression != self.publicationReadingProgression
        || useSafeArea != self.useSafeArea

      let navigationChanged = navigationRequest != nil && self.navigationID != navigationID
      if navigationChanged || shouldReload || appearanceChanged {
        // Without a request the document keeps the reader's place itself; a new one has none yet.
        pendingDestination =
          navigationRequest?.destination ?? (shouldReload ? .page(currentSubPageIndex) : pendingDestination)
      }

      self.navigationID = navigationID
      self.chapterURL = chapterURL
      self.chapterMediaType = chapterMediaType
      self.rootURL = rootURL
      self.mediaTypesByRelativePath = mediaTypesByRelativePath
      epubResourceSchemeHandler.configure(rootURL: rootURL, mediaTypesByRelativePath: mediaTypesByRelativePath)
      self.containerInsets = containerInsets
      self.tapScrollPercentage = normalizedTapScrollPercentage
      self.animateTapTurns = animateTapTurns
      self.theme = theme
      self.contentCSS = contentCSS
      self.readiumProperties = readiumProperties
      self.publicationLanguage = publicationLanguage
      self.publicationReadingProgression = publicationReadingProgression
      self.chapterIndex = chapterIndex
      self.totalChapters = totalChapters
      self.useSafeArea = useSafeArea

      guard isViewLoaded else { return }

      if appearanceChanged {
        applyContainerInsets()
      }

      applyTheme()
      refreshRunningLabels()
      if shouldReload || appearanceChanged {
        refreshDocumentStartUserScript()
      }
      if shouldReload {
        loadContentIfNeeded(force: true)
      } else if appearanceChanged || navigationChanged {
        applyPagination(
          scrollToPage: pendingDestination?.estimatedPageIndex(pageCount: totalPagesInChapter) ?? currentSubPageIndex)
      }
    }

    private static func normalizedTapScrollPercentage(_ value: Double) -> Double {
      min(100.0, max(25.0, value))
    }

    private func loadContentIfNeeded(force: Bool) {
      guard let chapterURL, let rootURL else { return }
      // The web view loads the chapter through the resource scheme, so the raw
      // chapter URL never matches; compare the rewritten scheme URL instead.
      let chapterSchemeURL = EpubResourceScheme.url(for: chapterURL, rootURL: rootURL)
      let urlMatches =
        chapterSchemeURL != nil && webView.url?.deletingFragment == chapterSchemeURL

      if urlMatches && isContentLoaded {
        applyPagination(scrollToPage: currentSubPageIndex)
        return
      }

      if !force && urlMatches {
        return
      }

      isContentLoaded = false
      detectedVerticalLayout = false
      readyToken += 1
      scrollsSideways = false
      lastKnownDocumentScrollOffset = 0
      lastKnownDocumentContentExtent = 0
      lastKnownDocumentViewportExtent = 0
      totalPagesInChapter = 1
      webView.alpha = 0.01
      loadingIndicator?.startAnimating()
      refreshDocumentStartUserScript()

      documentNavigation = webView.loadEPUBDocument(url: chapterURL, rootURL: rootURL)
    }

    /// Installs the CSS/theme payload as a document-start user script so the
    /// first paint already has the theme applied, shrinking the white flash.
    private func refreshDocumentStartUserScript() {
      guard isViewLoaded else { return }
      let controller = webView.configuration.userContentController
      EpubWebView.resetDocumentScripts(in: controller)
      let js = WebPubThemeJavaScriptBuilder.makeInjectCSSScript(
        contentCSS: contentCSS,
        readiumProperties: readiumProperties,
        readiumPropertyKeys: EpubThemePreferences.readiumPropertyKeys,
        language: publicationLanguage,
        readingProgression: publicationReadingProgression,
        forceVerticalLayout: detectedVerticalLayout
      )
      controller.addUserScript(
        WKUserScript(
          source: js,
          injectionTime: .atDocumentStart,
          forMainFrameOnly: true
        ))
    }

    private func refreshRunningLabels() {
      runningLabelsView?.apply(
        viewModel.runningLabels(
          chapterIndex: chapterIndex,
          pageIndex: currentSubPageIndex,
          pageCount: totalPagesInChapter,
          isContent: isContentLoaded
        )
      )
    }

    private func reportCurrentPosition(
      origin: EpubPositionOrigin = .layout, resolvedAnchor: EpubContentAnchor? = nil, anchorWasFound: Bool = true
    ) {
      refreshRunningLabels()
      onPageDidChange?(
        EpubPageLanding(
          chapterIndex: chapterIndex, pageIndex: currentSubPageIndex,
          layout: .content(pageCount: totalPagesInChapter), navigationID: renderedNavigationID,
          origin: origin, anchorWasFound: anchorWasFound, resolvedAnchor: resolvedAnchor
        ))
    }

    /// Scrolls to an in-document anchor (footnote, cross-reference) and reports
    /// the offset it landed on, or nil when the anchor does not exist.
    private func scrollToAnchor(_ anchor: EpubContentAnchor, completion: @escaping (CGFloat?) -> Void) {
      guard isContentLoaded else {
        completion(nil)
        return
      }
      let js = WebPubPagedJavaScriptBuilder.makeScrollToDocumentAnchorScript(anchor: anchor)
      let requestID = navigationID
      webView.evaluateJavaScript(js) { [weak self] result, _ in
        guard let self, self.navigationID == requestID else { return }
        completion((result as? Double).map { CGFloat($0) })
      }
    }

    func webView(
      _ webView: WKWebView,
      decidePolicyFor navigationAction: WKNavigationAction,
      decisionHandler: @escaping @MainActor @Sendable (WKNavigationActionPolicy) -> Void
    ) {
      guard navigationAction.navigationType == .linkActivated,
        let url = navigationAction.request.url
      else {
        decisionHandler(.allow)
        return
      }

      // In-book links stay inside the reader; external links are opened by
      // the platform browser via the UI layer.
      let isInBook =
        url.scheme == EpubResourceScheme.scheme
        || url.scheme == "file"
        || url.scheme == nil
      guard isInBook else {
        decisionHandler(.cancel)
        return
      }

      decisionHandler(.cancel)
      onLinkTap?(EpubWebView.link(url, from: navigationAction.sourceFrame, in: webView))
    }

    private var documentNavigation: WKNavigation?

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
      reportDocumentFailure(error, navigation: navigation)
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
      reportDocumentFailure(error, navigation: navigation)
    }

    private func reportDocumentFailure(_ error: Error, navigation: WKNavigation?) {
      guard let navigation, navigation === documentNavigation else { return }
      let failure = error as NSError
      guard failure.domain != NSURLErrorDomain || failure.code != NSURLErrorCancelled else { return }
      documentNavigation = nil
      loadingIndicator?.stopAnimating()
      onDocumentLoadFailed?(error, chapterIndex, rootURL)
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
      isContentLoaded = true
      applyPagination(
        scrollToPage: pendingDestination?.estimatedPageIndex(pageCount: totalPagesInChapter) ?? currentSubPageIndex)
    }

    override func viewDidLayoutSubviews() {
      super.viewDidLayoutSubviews()
      let size = view.bounds.size
      let webViewSize = webView?.bounds.size ?? .zero
      guard size.width > 0, size.height > 0 else {
        return
      }

      if webViewSize != lastLayoutSize {
        lastLayoutSize = webViewSize

        if webViewSize.width > 0 && webViewSize.height > 0 {
          refreshDisplay()
        }
      }
    }

    @objc private func handleAppDidBecomeActive() {
      refreshDisplay()
    }

    func refreshDisplay() {
      applyPagination(scrollToPage: currentSubPageIndex)
    }

    private func applyPagination(scrollToPage pageIndex: Int) {
      guard isViewLoaded else { return }
      guard isContentLoaded else { return }
      let size = webView.bounds.size
      guard size.width > 0, size.height > 0 else { return }

      if webView.alpha < 0.1 {
        webView.alpha = 0.01
        loadingIndicator?.startAnimating()
      }

      readyToken += 1
      let currentReadyToken = readyToken
      paginationNavigationID = navigationID
      injectCSS(
        contentCSS,
        readiumProperties: readiumProperties,
        readiumPropertyKeys: EpubThemePreferences.readiumPropertyKeys,
        language: publicationLanguage,
        readingProgression: publicationReadingProgression
      ) { [weak self] in
        guard let self, currentReadyToken == readyToken else { return }
        self.injectPaginationJS(
          targetPageIndex: pageIndex,
          preferLastPage: self.pendingDestination == .lastPage,
          token: currentReadyToken
        )
      }
    }

    private func scrollToOffset(_ targetOffset: CGFloat, input: ReaderNavigationAction, animated: Bool = true) {
      guard isContentLoaded else { return }
      guard effectiveViewportExtent > 0 else { return }
      let clampedOffset = min(max(0, targetOffset), scrollPagination.maximumOffset)

      scrollOrigin = .navigation(input)
      scrollDocument(to: clampedOffset, animated: animated)

      let newPageIndex = scrollPagination.pageIndex(at: clampedOffset)
      let clampedIndex = max(0, min(totalPagesInChapter - 1, newPageIndex))
      if clampedIndex != currentSubPageIndex {
        currentSubPageIndex = clampedIndex
        reportCurrentPosition(origin: scrollOrigin)
      }
    }

    private var scrollPagination: EpubScrollPagination {
      EpubScrollPagination(contentHeight: effectiveContentExtent, viewportHeight: effectiveViewportExtent)
    }

    private var effectiveViewportExtent: CGFloat {
      let domViewportExtent = lastKnownDocumentViewportExtent
      if domViewportExtent > 0 {
        return domViewportExtent
      }
      return scrollsSideways ? webView.bounds.width : webView.bounds.height
    }

    private var effectiveContentExtent: CGFloat {
      let content = webView.scrollView.contentSize
      return max(
        scrollsSideways ? content.width : content.height,
        lastKnownDocumentContentExtent,
        effectiveViewportExtent
      )
    }

    private var isNearDocumentStart: Bool {
      lastKnownDocumentScrollOffset <= documentBoundaryTolerance
    }

    private var isNearDocumentEnd: Bool {
      lastKnownDocumentScrollOffset >= max(0, scrollPagination.maximumOffset - documentBoundaryTolerance)
    }

    private func scrollDocument(to targetOffset: CGFloat, animated: Bool) {
      // A programmatic scroll while a finger is held invalidates the touch-down hit.
      imageHitPrefetchToken = UUID()
      prefetchedImageTarget = nil
      let clampedOffset = max(0, targetOffset)
      lastKnownDocumentScrollOffset = clampedOffset
      let offset = Double(clampedOffset)
      let duration = animated && animateTapTurns ? 0.3 : 0
      let js = WebPubPagedJavaScriptBuilder.makeScrollDocumentScript(
        targetOffset: offset, duration: duration, token: readyToken
      )

      webView.evaluateJavaScript(js, completionHandler: nil)
    }

    private func updateDocumentMetrics(from body: [String: Any]) {
      if let sideways = body["scrollsSideways"] as? Bool {
        scrollsSideways = sideways
      }
      if let contentExtent = body["contentExtent"] as? Double, contentExtent > 0 {
        lastKnownDocumentContentExtent = CGFloat(contentExtent)
      }
      if let viewportExtent = body["viewportExtent"] as? Double, viewportExtent > 0 {
        lastKnownDocumentViewportExtent = CGFloat(viewportExtent)
      }
      if let scrollOffset = body["scrollOffset"] as? Double, scrollOffset >= 0 {
        lastKnownDocumentScrollOffset = CGFloat(scrollOffset)
      }
    }

    private func injectPaginationJS(targetPageIndex: Int, preferLastPage: Bool, token: Int) {
      let js = WebPubPagedJavaScriptBuilder.makeScrolledPaginationScript(
        targetPageIndex: targetPageIndex,
        preferLastPage: preferLastPage,
        token: token,
        requiresFullExtent: pendingDestination?.progression != nil || requiresFullExtentProvider?(chapterIndex) == true,
        waitForStableLayout: true,
        targetProgression: pendingDestination?.progression,
        keepsPlace: pendingDestination == nil,
        paginationLayout: paginationLayout
      )

      webView.evaluateJavaScript(js, completionHandler: nil)
    }

    func userContentController(
      _ userContentController: WKUserContentController,
      didReceive message: WKScriptMessage
    ) {
      guard let body = message.body as? [String: Any] else { return }
      guard let type = body["type"] as? String else { return }
      guard paginationNavigationID == navigationID else { return }
      if let token = body["token"] as? Int, token != readyToken {
        return
      }

      if type == "writingModeMismatch" {
        guard !detectedVerticalLayout else { return }
        detectedVerticalLayout = true
        refreshDocumentStartUserScript()
        applyPagination(
          scrollToPage: pendingDestination?.estimatedPageIndex(pageCount: totalPagesInChapter) ?? currentSubPageIndex)
        return
      }

      updateDocumentMetrics(from: body)

      if let total = body["totalPages"] as? Int {
        let normalizedTotal = max(1, total)
        if type == "ready" || normalizedTotal != totalPagesInChapter {
          totalPagesInChapter = normalizedTotal
          onPageCountReady?(chapterIndex, normalizedTotal, paginationNavigationID)
        } else {
          totalPagesInChapter = normalizedTotal
        }
      }

      if type == "ready" {
        renderedNavigationID = paginationNavigationID
        if let total = body["totalPages"] as? Int {
          let normalizedTotal = max(1, total)
          let actualPage = max(0, min(normalizedTotal - 1, body["currentPage"] as? Int ?? currentSubPageIndex))

          currentSubPageIndex = actualPage

          // Land on a pending in-book anchor (cross-chapter link) now that
          // the document is laid out.
          if let anchor = pendingAnchorProvider?(chapterIndex) {
            scrollToAnchor(anchor.anchor) { [weak self] offset in
              guard let self, navigationID == anchor.id else { return }
              if let offset {
                lastKnownDocumentScrollOffset = offset
              } else {
                scrollDocument(to: 0, animated: false)
              }
              currentSubPageIndex = scrollPagination.pageIndex(at: lastKnownDocumentScrollOffset)
              reportCurrentPosition(resolvedAnchor: anchor.anchor, anchorWasFound: offset != nil)
            }
          }
        }

        pendingDestination = nil
        loadingIndicator?.stopAnimating()
        webView.alpha = 1
        reportCurrentPosition()
      } else if type == "scroll" || type == "layout" || type == "navigation" {
        let actualPage = max(
          0,
          min(totalPagesInChapter - 1, body["currentPage"] as? Int ?? currentSubPageIndex)
        )
        if currentSubPageIndex != actualPage {
          currentSubPageIndex = actualPage
          let scrollView = webView.scrollView
          let nativeScroll = scrollView.isDragging || scrollView.isDecelerating
          if type != "layout", nativeScroll {
            reportCurrentPosition(origin: scrollOrigin)
          } else {
            reportCurrentPosition(origin: webView.scrollOrigin(for: body))
          }
        }
      }
    }

    private func injectCSS(
      _ css: String,
      readiumProperties: [String: String?],
      readiumPropertyKeys: [String],
      language: String?,
      readingProgression: WebPubReadingProgression?,
      completion: (() -> Void)? = nil
    ) {
      let js = WebPubThemeJavaScriptBuilder.makeInjectCSSScript(
        contentCSS: css,
        readiumProperties: readiumProperties,
        readiumPropertyKeys: readiumPropertyKeys,
        language: language,
        readingProgression: readingProgression,
        forceVerticalLayout: detectedVerticalLayout
      )
      webView.evaluateJavaScript(js) { _, _ in
        completion?()
      }
    }

    // MARK: - UIScrollViewDelegate

    private var scrollOrigin: EpubPositionOrigin = .layout

    func scrollViewWillBeginDragging(_ scrollView: UIScrollView) {
      scrollOrigin = .input
      viewModel.setControlsVisible(false)
    }

    func scrollViewDidEndDecelerating(_ scrollView: UIScrollView) {
      updateCurrentPageFromScroll()
    }

    func scrollViewDidEndDragging(_ scrollView: UIScrollView, willDecelerate decelerate: Bool) {
      if !decelerate {
        updateCurrentPageFromScroll()
      }
    }

    func scrollViewDidScroll(_ scrollView: UIScrollView) {
      guard isContentLoaded else { return }
      guard !isBoundaryTransitionInFlight else { return }

      let viewport = webView.bounds.size
      guard viewport.width > 0, viewport.height > 0 else { return }

      let startOverscroll = max(0, -currentScrollOffset)
      let endOverscroll = max(0, currentScrollOffset - maximumScrollOffset)

      var candidateDirection: BoundaryDirection?
      var overscrollDistance: CGFloat = 0

      if startOverscroll > 0, chapterIndex > 0, isNearDocumentStart, startOverscroll >= endOverscroll {
        candidateDirection = .previousChapter
        overscrollDistance = startOverscroll
      } else if endOverscroll > 0, chapterIndex < totalChapters - 1, isNearDocumentEnd {
        candidateDirection = .nextChapter
        overscrollDistance = endOverscroll
      }

      guard let candidateDirection, overscrollDistance >= boundaryOverscrollThreshold else {
        if boundaryReadyDirection != nil {
          boundaryReadyDirection = nil
          hideBoundaryHint()
        }
        return
      }

      if boundaryReadyDirection != candidateDirection {
        boundaryReadyDirection = candidateDirection
        showBoundaryHint(for: candidateDirection, autoHideAfter: nil)
        HapticFeedback.light()
      }
    }

    func scrollViewWillEndDragging(
      _ scrollView: UIScrollView,
      withVelocity velocity: CGPoint,
      targetContentOffset: UnsafeMutablePointer<CGPoint>
    ) {
      guard isContentLoaded else { return }
      guard let direction = boundaryReadyDirection else {
        hideBoundaryHint()
        return
      }

      switch direction {
      case .previousChapter:
        targetContentOffset.pointee = contentOffset(for: 0)
      case .nextChapter:
        targetContentOffset.pointee = contentOffset(for: maximumScrollOffset)
      }
      triggerBoundaryNavigation(direction)
    }

    private func triggerBoundaryNavigation(_ direction: BoundaryDirection) {
      guard !isBoundaryTransitionInFlight, case .navigation(let input) = scrollOrigin else { return }
      isBoundaryTransitionInFlight = true
      boundaryReadyDirection = nil
      showBoundaryHint(for: direction, autoHideAfter: boundaryHintDuration)

      DispatchQueue.main.asyncAfter(deadline: .now() + boundaryTransitionDelay) { [weak self] in
        guard let self else { return }
        switch direction {
        case .previousChapter:
          if self.chapterIndex > 0 {
            self.onChapterNavigationNeeded?(self.chapterIndex - 1, input)
          }
        case .nextChapter:
          if self.chapterIndex < self.totalChapters - 1 {
            self.onChapterNavigationNeeded?(self.chapterIndex + 1, input)
          } else {
            self.onEndReached?(input)
          }
        }
        self.isBoundaryTransitionInFlight = false
      }
    }

    private func showBoundaryHint(for direction: BoundaryDirection, autoHideAfter delay: TimeInterval? = nil) {
      boundaryHintHideWorkItem?.cancel()

      let showView: UIVisualEffectView?
      let hideView: UIVisualEffectView?
      let initialTransform: CGAffineTransform
      switch direction {
      case .previousChapter:
        showView = topBoundaryIndicatorView
        hideView = bottomBoundaryIndicatorView
        initialTransform = CGAffineTransform(translationX: 0, y: -10)
      case .nextChapter:
        showView = bottomBoundaryIndicatorView
        hideView = topBoundaryIndicatorView
        initialTransform = CGAffineTransform(translationX: 0, y: 10)
      }

      if let hideView {
        hideView.alpha = 0
      }
      guard let showView else { return }
      showView.transform = initialTransform
      UIView.animate(withDuration: 0.18, delay: 0, options: [.curveEaseOut]) {
        showView.alpha = 1
        showView.transform = .identity
      }

      guard let delay else { return }
      let workItem = DispatchWorkItem { [weak self] in
        self?.hideBoundaryHint()
      }
      boundaryHintHideWorkItem = workItem
      DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: workItem)
    }

    private func hideBoundaryHint() {
      boundaryHintHideWorkItem?.cancel()
      boundaryHintHideWorkItem = nil
      UIView.animate(withDuration: 0.18, delay: 0, options: [.curveEaseIn]) {
        self.topBoundaryIndicatorView?.alpha = 0
        self.bottomBoundaryIndicatorView?.alpha = 0
      }
    }

    private func updateCurrentPageFromScroll() {
      guard isContentLoaded else { return }
      guard effectiveViewportExtent > 0 else { return }

      let scrollOffset =
        lastKnownDocumentViewportExtent > 0
        ? lastKnownDocumentScrollOffset
        : currentScrollOffset
      let newPageIndex = scrollPagination.pageIndex(at: scrollOffset)
      let clampedIndex = max(0, min(totalPagesInChapter - 1, newPageIndex))

      if clampedIndex != currentSubPageIndex {
        currentSubPageIndex = clampedIndex
        reportCurrentPosition(origin: scrollOrigin)
      }
    }

    // MARK: - UIGestureRecognizerDelegate

    func gestureRecognizer(
      _ gestureRecognizer: UIGestureRecognizer,
      shouldRecognizeSimultaneouslyWith otherGestureRecognizer: UIGestureRecognizer
    ) -> Bool {
      // Allow tap gesture to work alongside scroll view gestures
      return true
    }

    func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
      if gestureRecognizer === longPressGestureRecognizer {
        return isContentLoaded && prefetchedImageTarget != nil
          && webView.scrollView.panGestureRecognizer.state == .possible
      }
      return true
    }

    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
      if let view = touch.view, view is UIControl {
        return false
      }
      return true
    }
  }
#endif
