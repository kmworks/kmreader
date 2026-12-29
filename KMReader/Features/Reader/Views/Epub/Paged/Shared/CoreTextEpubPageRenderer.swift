#if os(iOS)
  import UIKit
  import YueduCoreText

  @MainActor
  final class CoreTextEpubPageRenderer: EpubPageRenderer {
    private weak var host: EpubPageViewController?
    private var configuration: EpubChapterConfiguration
    private let displayView = CoreTextDisplayListView()
    private let selectionController = CoreTextTextSelectionController()
    private var sourceText = ""
    private var anchorOffsets: [String: Int] = [:]
    private var displayLists: [DisplayList] = []
    private var linkRegions: [LinkInteractionRegionSet] = []
    private var layoutTask: Task<Void, Never>?
    private var layoutOperation: CoreTextEpubLayoutOperation?
    private(set) var layoutGeneration = 0
    private var layoutSize: CGSize = .zero
    /// Source character that marks the reader's place in the chapter, kept
    /// across relayouts until another page is shown.
    private var placeOffset: Int?
    private var isReadingPlaceHeld = false
    private var settleCompletions: [() -> Void] = []
    private var errorView: CoreTextChapterErrorView?
    private(set) var isContentLoaded = false

    var contentView: UIView { displayView }
    let refreshesWhenAppearingWithSameGeometry = true
    let reloadsOnAppearanceChange = true
    let forcesReloadWhenEnsured = false

    init(host: EpubPageViewController, configuration: EpubChapterConfiguration) {
      self.host = host
      self.configuration = configuration
      selectionController.translationPresenter = configuration.translationPresenter
      selectionController.speechLanguage = configuration.publicationLanguage
      selectionController.onActiveChange = { [weak host] active in
        host?.rendererTextSelectionDidChangeActive(active)
      }
    }

    deinit {
      layoutTask?.cancel()
      layoutOperation = nil
    }

    func install(in container: UIView) {
      selectionController.translationAnchorView = host?.view ?? container
      displayView.alpha = 0.01
      container.addSubview(displayView)
      displayView.translatesAutoresizingMaskIntoConstraints = false
      NSLayoutConstraint.activate([
        displayView.leadingAnchor.constraint(equalTo: container.leadingAnchor),
        displayView.trailingAnchor.constraint(equalTo: container.trailingAnchor),
        displayView.topAnchor.constraint(equalTo: container.topAnchor),
        displayView.bottomAnchor.constraint(equalTo: container.bottomAnchor),
      ])
      applyTheme(configuration.theme)
    }

    func configure(_ configuration: EpubChapterConfiguration) {
      if configuration.chapterIndex != self.configuration.chapterIndex {
        layoutSize = .zero
        placeOffset = nil
        isReadingPlaceHeld = false
      }
      self.configuration = configuration
      selectionController.translationPresenter = configuration.translationPresenter
      selectionController.speechLanguage = configuration.publicationLanguage
    }

    func applyTheme(_ theme: ReaderTheme) {
      displayView.backgroundColor = theme.uiColorBackground
      errorView?.applyTheme(theme)
    }

    func loadIfNeeded(force: Bool) {
      guard let host else { return }
      guard let chapterURL = configuration.chapterURL, let rootURL = configuration.rootURL else {
        installErrorPage(
          CoreTextEpubError.message(
            for: AppErrorType.missingRequiredData(message: "Missing EPUB chapter resources.")))
        return
      }
      let viewportSize = displayView.bounds.size
      guard viewportSize.width > 0, viewportSize.height > 0 else { return }

      if !force {
        if isContentLoaded && layoutSize == viewportSize {
          showPage(at: host.currentSubPageIndex)
          return
        }
        if layoutTask != nil && layoutSize == viewportSize { return }
      }

      layoutGeneration += 1
      let generation = layoutGeneration
      layoutTask?.cancel()
      layoutOperation?.cancel()
      layoutTask = nil
      layoutOperation = nil
      layoutSize = viewportSize
      displayView.searchRange = nil
      sourceText = ""
      anchorOffsets = [:]
      displayLists = []
      linkRegions = []
      isContentLoaded = false
      host.rendererWillPaginate()
      displayView.displayList = nil
      errorView?.removeFromSuperview()
      errorView = nil
      displayView.alpha = 0.01
      host.rendererStartLoading()

      let configuration = configuration
      layoutTask = Task { [weak self] in
        guard let self else { return }
        do {
          let operation = CoreTextEpubLayoutOperation(
            rootURL: rootURL,
            chapterURL: chapterURL,
            preferences: configuration.preferences,
            theme: configuration.theme,
            flowStyle: .paged,
            viewportSize: viewportSize,
            publicationLanguage: configuration.publicationLanguage,
            publicationReadingProgression: configuration.publicationReadingProgression,
            generation: generation
          )
          self.layoutOperation = operation
          let chapter = try await operation.makePagedChapter(spineIndex: configuration.chapterIndex)
          guard generation == self.layoutGeneration else { return }
          guard !chapter.pages.isEmpty else {
            throw AppErrorType.noRenderablePages
          }
          self.sourceText = chapter.sourceText
          self.anchorOffsets = chapter.anchorOffsets
          self.layoutTask = nil
          self.layoutOperation = nil
          self.installPages(chapter.pages, linkRegions: chapter.linkRegions)
        } catch {
          guard generation == self.layoutGeneration else { return }
          if case HTMLLayoutError.cancelled = error { return }
          if error is CancellationError { return }
          self.layoutTask = nil
          self.layoutOperation = nil
          self.installErrorPage(CoreTextEpubError.message(for: error))
        }
      }
    }

    private func installErrorPage(_ message: String) {
      guard let host, errorView == nil else { return }
      selectionController.clearSelection()
      displayView.searchRange = nil
      sourceText = ""
      anchorOffsets = [:]
      displayLists = []
      linkRegions = []
      let errorView = CoreTextChapterErrorView(
        message: message, theme: configuration.theme,
        onUseWebView: { [weak host] in host?.onUseWebView?() })
      errorView.translatesAutoresizingMaskIntoConstraints = false
      displayView.addSubview(errorView)
      NSLayoutConstraint.activate([
        errorView.leadingAnchor.constraint(equalTo: displayView.leadingAnchor),
        errorView.trailingAnchor.constraint(equalTo: displayView.trailingAnchor),
        errorView.topAnchor.constraint(equalTo: displayView.topAnchor),
        errorView.bottomAnchor.constraint(equalTo: displayView.bottomAnchor),
      ])
      self.errorView = errorView
      isContentLoaded = true
      showPage(at: 0)
      host.rendererDidFail()
      host.rendererStopLoading()
      finishSettleCompletions()
    }

    private func installPages(_ pages: [DisplayList], linkRegions: [LinkInteractionRegionSet]) {
      guard let host else { return }
      displayLists = pages
      self.linkRegions = linkRegions
      isContentLoaded = true
      bindSelection(pageIndex: host.currentSubPageIndex)
      // While a turn previews another page, keep showing it: restoring the held
      // origin here would revert the turn and strand the hold.
      host.rendererDidFinishPagination(
        pages.count,
        placePageIndex: isReadingPlaceHeld
          ? nil : placeOffset.flatMap { CoreTextEpubAnchorResolver.page(drawing: $0, in: pages) })
      host.rendererStopLoading()
      finishSettleCompletions()
    }

    private func showPage(at pageIndex: Int) {
      guard let host else { return }
      if errorView != nil {
        host.currentSubPageIndex = 0
        displayView.alpha = 1
        return
      }
      guard displayLists.indices.contains(pageIndex) else { return }
      host.currentSubPageIndex = pageIndex
      displayView.displayList = displayLists[pageIndex]
      if !isReadingPlaceHeld {
        placeOffset = CoreTextEpubAnchorResolver.placeOffset(keeping: placeOffset, on: displayLists[pageIndex])
      }
      bindSelection(pageIndex: pageIndex)
      displayView.layer.displayIfNeeded()
      displayView.alpha = 1
    }

    private func bindSelection(pageIndex: Int) {
      guard isContentLoaded, errorView == nil, displayLists.indices.contains(pageIndex) else {
        selectionController.clearSelection()
        return
      }
      selectionController.bind(
        contentView: displayView,
        displayList: displayLists[pageIndex],
        sourceText: sourceText
      )
    }

    private func finishSettleCompletions() {
      let completions = settleCompletions
      settleCompletions.removeAll()
      for completion in completions {
        completion()
      }
    }

    func prepareNavigation() {
      guard isContentLoaded, let host else { return }
      if errorView != nil {
        host.rendererDidFail()
      } else {
        host.rendererDidFinishPagination(displayLists.count)
      }
    }

    func applyPagination(scrollToPage pageIndex: Int) {
      guard configuration.chapterURL != nil, configuration.rootURL != nil else { return }
      let contentSize = displayView.bounds.size
      let shouldReload = !isContentLoaded || contentSize != layoutSize
      loadIfNeeded(force: shouldReload)
      if isContentLoaded {
        if errorView == nil {
          installPages(displayLists, linkRegions: linkRegions)
        } else {
          showPage(at: pageIndex)
        }
      }
    }

    func scrollToPage(_ pageIndex: Int, completion: (() -> Void)?) {
      guard isContentLoaded else {
        completion?()
        return
      }
      showPage(at: pageIndex)
      completion?()
    }

    func scrollToPageAndSettle(_ pageIndex: Int, completion: @escaping () -> Void) {
      guard let host else {
        completion()
        return
      }
      guard isContentLoaded else {
        host.rendererSetPendingPageIndex(pageIndex)
        settleCompletions.append(completion)
        if configuration.chapterURL != nil, configuration.rootURL != nil {
          loadIfNeeded(force: false)
        }
        return
      }
      showPage(at: pageIndex)
      completion()
    }

    func holdReadingPlace() {
      isReadingPlaceHeld = true
    }

    func releaseReadingPlace(capturing: Bool) {
      isReadingPlaceHeld = false
      guard capturing, let host, displayLists.indices.contains(host.currentSubPageIndex) else { return }
      placeOffset = CoreTextEpubAnchorResolver.placeOffset(
        keeping: placeOffset, on: displayLists[host.currentSubPageIndex])
    }

    func restoreReadingPlace(
      fallbackPage: Int, completion: @escaping (ReadingPlaceRestoration) -> Void
    ) {
      // Pending pagination resolves `placeOffset` itself in `installPages`, falling
      // back to the host's page index when there is no anchor.
      guard isContentLoaded else {
        completion(.pending)
        return
      }
      guard let placeOffset,
        let page = CoreTextEpubAnchorResolver.page(drawing: placeOffset, in: displayLists)
      else {
        completion(.unresolved)
        return
      }
      completion(.restored(page))
    }

    func scrollToAnchor(_ anchor: EpubContentAnchor, completion: @escaping (Int?) -> Void) {
      guard
        let resolved = CoreTextEpubAnchorResolver.resolve(
          anchor, sourceText: sourceText, anchors: anchorOffsets, in: displayLists)
      else {
        displayView.searchRange = nil
        completion(nil)
        return
      }
      displayView.searchRange = resolved.highlight
      showPage(at: resolved.page)
      completion(resolved.page)
    }

    func handleLinkTap(at point: CGPoint, in hostView: UIView, input: ReaderNavigationAction) -> Bool {
      guard let host,
        displayLists.indices.contains(host.currentSubPageIndex),
        linkRegions.indices.contains(host.currentSubPageIndex),
        let chapterURL = configuration.chapterURL
      else {
        return false
      }
      let contentPoint = displayView.convert(point, from: hostView)
      guard let region = linkRegions[host.currentSubPageIndex].hitTest(contentPoint),
        let url = URL(string: region.href, relativeTo: chapterURL)
      else {
        return false
      }
      host.onLinkTap?(EpubLinkActivation(url: url, input: input))
      return true
    }

    func requestImageTarget(
      at point: CGPoint, in hostView: UIView, completion: @escaping (EpubImageTarget?) -> Void
    ) {
      guard isContentLoaded, errorView == nil, let host,
        displayLists.indices.contains(host.currentSubPageIndex),
        let chapterURL = configuration.chapterURL,
        let rootURL = configuration.rootURL
      else {
        completion(nil)
        return
      }
      let contentPoint = displayView.convert(point, from: hostView)
      let target = CoreTextImageHitTest.target(
        in: displayLists[host.currentSubPageIndex],
        at: contentPoint,
        chapterIndex: configuration.chapterIndex,
        chapterURL: chapterURL,
        rootURL: rootURL
      )
      completion(target)
    }

    var textSelectionHandlePans: [UIPanGestureRecognizer] {
      selectionController.handlePanRecognizers
    }

    var isTextSelectionGestureActive: Bool {
      selectionController.isGestureActive
    }

    func noteTextSelectionTouchBegan(at point: CGPoint, in hostView: UIView) {
      selectionController.noteTouchBegan(at: displayView.convert(point, from: hostView))
    }

    func canBeginTextSelection(at point: CGPoint, in hostView: UIView) -> Bool {
      guard isContentLoaded, errorView == nil else { return false }
      return selectionController.canBeginSelection(at: displayView.convert(point, from: hostView))
    }

    func beginTextSelection(at point: CGPoint, in hostView: UIView) -> Bool {
      guard isContentLoaded, errorView == nil else { return false }
      return selectionController.beginSelection(at: displayView.convert(point, from: hostView))
    }

    func updateTextSelection(at point: CGPoint, in hostView: UIView) {
      selectionController.updateLongPressSelection(at: displayView.convert(point, from: hostView))
    }

    func endTextSelectionGesture() {
      selectionController.endLongPressSelection()
    }

    func handleTextSelectionTap(at point: CGPoint, in hostView: UIView) -> Bool {
      selectionController.handleTap(at: displayView.convert(point, from: hostView))
    }

    func clearTextSelection() {
      selectionController.clearSelection()
    }

    func prepareForSnapshot() {
      displayView.layer.displayIfNeeded()
    }
  }
#endif
