//
// WebPubPagedCoverView.swift
//
//

#if os(iOS)
  import SwiftUI
  import UIKit

  struct WebPubPagedCoverView: UIViewControllerRepresentable {
    @Bindable var viewModel: EpubReaderViewModel
    var renderingEngine: EpubRenderingEngine = .webView
    let preferences: EpubThemePreferences
    let colorScheme: ColorScheme
    let animateTapTurns: Bool
    var transitionKind: CoverTransitionKind = .slide
    let onEndReached: (ReaderNavigationAction) -> Void

    func makeCoordinator() -> Coordinator {
      Coordinator(self)
    }

    func makeUIViewController(context: Context) -> CoverEpubContainerViewController {
      let container = CoverEpubContainerViewController()
      container.coordinator = context.coordinator
      context.coordinator.containerViewController = container
      context.coordinator.installInitialLocation()
      return container
    }

    func updateUIViewController(_ container: CoverEpubContainerViewController, context: Context) {
      context.coordinator.parent = self
      context.coordinator.containerViewController = container
      defer { context.coordinator.hasCompletedInitialUpdate = true }

      if context.coordinator.currentController == nil {
        context.coordinator.installInitialLocation()
      }

      context.coordinator.navigateToPendingTarget()

      context.coordinator.reconfigureHosts()
    }

    // MARK: - Coordinator

    class Coordinator: NSObject, UIGestureRecognizerDelegate {
      var parent: WebPubPagedCoverView
      var currentChapterIndex: Int
      var currentPageIndex: Int
      var isAnimating = false
      var hasCompletedInitialUpdate = false
      weak var containerViewController: CoverEpubContainerViewController?

      private(set) var currentController: EpubPageViewController?
      private var nextController: EpubPageViewController?
      private var previousController: EpubPageViewController?

      private var panRecognizer: UIPanGestureRecognizer?
      private var tapRecognizer: UITapGestureRecognizer?
      private var longPressRecognizer: UILongPressGestureRecognizer?
      private var prefetchedImageTarget: EpubImageTarget?
      private var imageHitPrefetchToken = UUID()

      enum SlideDirection {
        case forward
        case backward
      }

      struct TurnTarget {
        let host: EpubPageViewController
        let chapterIndex: Int
        let subPageIndex: Int
        let isCrossChapter: Bool
        let isForward: Bool
        var destination: EpubNavigationDestination {
          isCrossChapter && !isForward ? .lastPage : .page(subPageIndex)
        }
      }

      private var panAction: ReaderNavigationAction?
      private(set) var session: SlideSession?

      struct SlideSession {
        let direction: SlideDirection
        let action: ReaderNavigationAction?
        let navigationID: UUID
        let target: TurnTarget
        let originPage: Int
        let overlay: UIView
        /// Owned per session: a cancelled overlay can outlive its session while it scrolls
        /// back, so a shared sweep would be torn down under the next session.
        let refreshSweep: PageRefreshSweepView?
        var offset: CGFloat = 0
      }

      private var rubberOffset: CGFloat = 0
      private var lastLayoutSize: CGSize = .zero

      private enum Metrics {
        static let minimumDragDistance: CGFloat = 1
        static let directionalDragBias: CGFloat = 4
        static let overscrollResistance: CGFloat = 0.2
        static let cancelThreshold: CGFloat = 0.5
        static let commitDistanceRatio: CGFloat = 0.18
        static let commitVelocityThreshold: CGFloat = 700
        static let movingShadowOpacity: Float = 0.12
        static let idleShadowOpacity: Float = 0.05
        static let movingShadowRadius: CGFloat = 5
        static let idleShadowRadius: CGFloat = 2
        static let movingShadowOffset: CGFloat = 3
        static let idleShadowOffset: CGFloat = 1
        static let animationDuration: TimeInterval = 0.3
        static let boundaryFeedbackMinimumOffset: CGFloat = 8
        static let refreshFullDragRatio: CGFloat = 0.9
      }

      /// Refresh keeps every page in place: the outgoing snapshot stays on top and a
      /// concealing sweep mask uncovers the already-turned live page beneath it.
      private var usesRefresh: Bool {
        parent.transitionKind.isRefresh
      }

      private var paginationLayout: WebPubPaginationLayout {
        WebPubPaginationLayout.resolve(
          language: parent.viewModel.publicationLanguage,
          readingProgression: parent.viewModel.publicationReadingProgression
        )
      }

      private var forwardDragSign: CGFloat {
        paginationLayout.reversesHorizontalGestureDirection ? 1 : -1
      }

      private var backwardDragSign: CGFloat {
        -forwardDragSign
      }

      init(_ parent: WebPubPagedCoverView) {
        self.parent = parent
        self.currentChapterIndex = parent.viewModel.currentChapterIndex
        self.currentPageIndex = parent.viewModel.currentPageIndex
        super.init()
      }

      func setupGestures(on view: UIView) {
        let pan = UIPanGestureRecognizer(target: self, action: #selector(handlePan(_:)))
        pan.maximumNumberOfTouches = 1
        pan.cancelsTouchesInView = false
        pan.delegate = self
        view.addGestureRecognizer(pan)
        panRecognizer = pan

        let tap = WebPubTapGestureRecognizer(target: self, action: #selector(handleTap(_:)))
        tap.cancelsTouchesInView = false
        tap.delegate = self
        view.addGestureRecognizer(tap)
        tapRecognizer = tap

        tap.require(toFail: pan)

        let longPress = UILongPressGestureRecognizer(target: self, action: #selector(handleLongPress(_:)))
        // Cancel the web touch once an image long-press begins so releasing over
        // a linked plate cannot activate the link underneath.
        longPress.cancelsTouchesInView = true
        longPress.delegate = self
        tap.require(toFail: longPress)
        if parent.renderingEngine == .coreText {
          pan.require(toFail: longPress)
        } else {
          longPress.require(toFail: pan)
        }
        view.addGestureRecognizer(longPress)
        longPressRecognizer = longPress
        tap.onTouchBegan = { [weak self] point in
          self?.prefetchImageTarget(at: point)
        }
      }

      private func prefetchImageTarget(at point: CGPoint) {
        let token = UUID()
        imageHitPrefetchToken = token
        prefetchedImageTarget = nil
        guard !isAnimating, let current = currentController else { return }
        current.requestImageTarget(at: point) { [weak self, weak current] target in
          guard let self, let current, self.currentController === current,
            self.imageHitPrefetchToken == token
          else { return }
          self.prefetchedImageTarget = target
        }
      }

      // MARK: - Installation

      // While the book is loading, the saved position is not known yet. Hosts
      // made then already carry the navigation it arrives with, so they would
      // ignore it and stay at the start of their chapter.
      func installInitialLocation() {
        let chapterIndex = parent.viewModel.currentChapterIndex
        let pageCount = parent.viewModel.chapterPageCount(at: chapterIndex) ?? 1
        let pageIndex = max(0, min(parent.viewModel.currentPageIndex, pageCount - 1))
        guard !parent.viewModel.isLoading,
          let controller = makeChapterViewController(chapterIndex: chapterIndex, subPageIndex: pageIndex)
        else { return }
        installDeck(around: controller, chapterIndex: chapterIndex, subPageIndex: pageIndex)
        commitLocation(chapterIndex: chapterIndex, pageIndex: pageIndex, notify: false)
      }

      // MARK: - Chapter hosts

      private var pageControllerFactory: EpubPageControllerFactory {
        EpubPageControllerFactory(
          viewModel: parent.viewModel,
          renderingEngine: parent.renderingEngine,
          preferences: parent.preferences,
          colorScheme: parent.colorScheme
        )
      }

      func makeChapterViewController(
        chapterIndex: Int,
        subPageIndex: Int,
        preferLastPageOnReady: Bool = false
      ) -> EpubPageViewController? {
        guard
          let controller = pageControllerFactory.makeController(
            chapterIndex: chapterIndex,
            subPageIndex: subPageIndex,
            preferLastPageOnReady: preferLastPageOnReady
          )
        else { return nil }
        wireController(controller)
        controller.onLinkTap = { [weak self] link in
          self?.parent.viewModel.followLink(link)
        }
        controller.pendingAnchorProvider = { [weak self, weak controller] chapterIndex in
          guard let self, let controller, self.currentController === controller, self.session == nil else { return nil }
          return self.parent.viewModel.pendingAnchorNavigation(for: chapterIndex)
        }
        controller.loadViewIfNeeded()
        return controller
      }

      func navigateToPendingTarget() {
        if let targetChapterIndex = parent.viewModel.targetChapterIndex,
          let targetPageIndex = parent.viewModel.targetPageIndex,
          !isAnimating,
          session == nil,
          targetChapterIndex >= 0,
          targetChapterIndex < parent.viewModel.chapterCount,
          targetChapterIndex != currentChapterIndex
            || targetPageIndex != currentPageIndex
        {
          let pageCount = parent.viewModel.chapterPageCount(at: targetChapterIndex) ?? 1
          let isLastPageRequest = targetPageIndex < 0
          let normalizedPageIndex =
            isLastPageRequest
            ? max(0, pageCount - 1)
            : max(0, min(targetPageIndex, pageCount - 1))

          if let target = prepareTurnTarget(
            chapterIndex: targetChapterIndex,
            subPageIndex: normalizedPageIndex,
            preferLastPageOnReady: isLastPageRequest
          ) {
            let shouldAnimate =
              hasCompletedInitialUpdate && parent.animateTapTurns
              && parent.viewModel.navigationRequest?.destination.requiresFullExtent != true
            if shouldAnimate {
              animateTransition(to: target)
            } else {
              installDeck(
                around: target.host,
                chapterIndex: target.chapterIndex,
                subPageIndex: target.subPageIndex
              )
              commitLocation(
                chapterIndex: target.chapterIndex,
                pageIndex: target.subPageIndex,
                notify: true
              )
            }
          }
        }
      }

      private func wireController(_ controller: EpubPageViewController) {
        controller.onPositionSettled = { [weak self, weak controller] landing in
          guard let self, let controller, controller.isNavigationCurrent else { return }
          guard self.currentController === controller, self.session == nil else { return }
          let chapterIndex = controller.chapterIndex
          let pageIndex = landing.pageIndex
          self.currentChapterIndex = chapterIndex
          self.currentPageIndex = pageIndex
          controller.land(landing, in: self.parent.viewModel)
        }
        if parent.renderingEngine == .coreText {
          controller.isTextSelectionHostActive = { [weak self, weak controller] in
            guard let self, let controller else { return false }
            return self.currentController === controller && self.session == nil && !self.isAnimating
          }
          controller.onTextSelectionActiveChange = { [weak self] active in
            if active { self?.parent.viewModel.setControlsVisible(false) }
          }
        }
      }

      private func reconfigureHost(_ controller: EpubPageViewController) {
        pageControllerFactory.reconfigure(controller)
      }

      func reconfigureHosts() {
        if let currentController { reconfigureHost(currentController) }
        if let nextController { reconfigureHost(nextController) }
        if let previousController { reconfigureHost(previousController) }
        if !isAnimating, session == nil {
          if let currentController { pageControllerFactory.prepareNavigation(on: currentController) }
          if let nextController { pageControllerFactory.prepareNavigation(on: nextController) }
          if let previousController { pageControllerFactory.prepareNavigation(on: previousController) }
        }
      }

      // MARK: - Deck management

      func installDeck(
        around controller: EpubPageViewController,
        chapterIndex: Int,
        subPageIndex: Int
      ) {
        guard let container = containerViewController else { return }

        let detached = [currentController, nextController, previousController]
          .compactMap { $0 }
          .filter { $0 !== controller }
        for host in detached {
          host.clearTextSelection()
          removeChildController(host, from: container)
        }
        nextController = nil
        previousController = nil

        currentController = controller
        addChildController(controller, to: container)
        controller.view.frame = container.view.bounds
        controller.view.isHidden = false
        controller.view.layer.zPosition = 1
        configureSlot(controller.view, isFront: true)
        if controller.currentSubPageIndex != subPageIndex, !controller.awaitsFullExtent {
          controller.scrollToPageIndex(subPageIndex)
        }

        prepareNeighbors(
          chapterIndex: chapterIndex,
          subPageIndex: subPageIndex,
          reusing: detached
        )
      }

      private func prepareNeighbors(
        chapterIndex: Int,
        subPageIndex: Int,
        reusing: [EpubPageViewController] = []
      ) {
        guard let container = containerViewController else { return }

        if let nextTarget = nextPageTarget(chapterIndex: chapterIndex, subPageIndex: subPageIndex),
          nextTarget.chapterIndex != chapterIndex
        {
          if nextController?.chapterIndex != nextTarget.chapterIndex {
            removeChildController(nextController, from: container)
            nextController = nil
            let reused = reusing.first { $0.chapterIndex == nextTarget.chapterIndex }
            if let host = reused
              ?? makeChapterViewController(
                chapterIndex: nextTarget.chapterIndex,
                subPageIndex: nextTarget.subPageIndex,
                preferLastPageOnReady: nextTarget.preferLastPage
              )
            {
              if host.currentSubPageIndex != nextTarget.subPageIndex, !nextTarget.preferLastPage {
                host.scrollToPageIndex(nextTarget.subPageIndex)
              }
              nextController = host
              adoptNeighbor(host, in: container)
            }
          }
        } else {
          removeChildController(nextController, from: container)
          nextController = nil
        }

        if let prevTarget = previousPageTarget(chapterIndex: chapterIndex, subPageIndex: subPageIndex),
          prevTarget.chapterIndex != chapterIndex
        {
          if previousController?.chapterIndex != prevTarget.chapterIndex {
            removeChildController(previousController, from: container)
            previousController = nil
            let reused = reusing.first { $0.chapterIndex == prevTarget.chapterIndex }
            if let host = reused
              ?? makeChapterViewController(
                chapterIndex: prevTarget.chapterIndex,
                subPageIndex: prevTarget.subPageIndex,
                preferLastPageOnReady: prevTarget.preferLastPage
              )
            {
              if host.currentSubPageIndex != prevTarget.subPageIndex, !prevTarget.preferLastPage {
                host.scrollToPageIndex(prevTarget.subPageIndex)
              }
              previousController = host
              adoptNeighbor(host, in: container)
            }
          }
        } else {
          removeChildController(previousController, from: container)
          previousController = nil
        }
      }

      private func adoptNeighbor(_ host: EpubPageViewController, in container: UIViewController) {
        reconfigureHost(host)
        addChildController(host, to: container)
        host.view.frame = container.view.bounds
        // Hidden web views get their rAF-driven pagination stalled until revealed,
        // so neighbors stay compositing underneath the opaque current page.
        host.view.isHidden = false
        host.view.layer.zPosition = 0
        configureSlot(host.view, isFront: false)
        host.loadViewIfNeeded()
        host.forceEnsureContentLoaded()
      }

      private func configureSlot(_ view: UIView, isFront: Bool) {
        view.isUserInteractionEnabled = isFront
        view.accessibilityElementsHidden = !isFront
      }

      private func addChildController(_ child: EpubPageViewController, to parent: UIViewController) {
        guard child.parent !== parent else { return }
        if child.parent != nil {
          child.willMove(toParent: nil)
          child.view.removeFromSuperview()
          child.removeFromParent()
        }
        parent.addChild(child)
        parent.view.addSubview(child.view)
        child.view.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        child.didMove(toParent: parent)
      }

      private func removeChildController(_ child: EpubPageViewController?, from parent: UIViewController) {
        guard let child, child.parent === parent else { return }
        child.willMove(toParent: nil)
        child.view.removeFromSuperview()
        child.removeFromParent()
      }

      private func nextPageTarget(
        chapterIndex: Int,
        subPageIndex: Int
      ) -> EpubPageTarget? {
        EpubPageTargetResolver.next(
          chapterIndex: chapterIndex,
          subPageIndex: subPageIndex,
          viewModel: parent.viewModel
        )
      }

      private func previousPageTarget(
        chapterIndex: Int,
        subPageIndex: Int
      ) -> EpubPageTarget? {
        EpubPageTargetResolver.previous(
          chapterIndex: chapterIndex,
          subPageIndex: subPageIndex,
          viewModel: parent.viewModel
        )
      }

      func prepareTurnTarget(
        chapterIndex: Int,
        subPageIndex: Int,
        preferLastPageOnReady: Bool
      ) -> TurnTarget? {
        guard let current = currentController else { return nil }
        let isForward =
          chapterIndex > currentChapterIndex
          || (chapterIndex == currentChapterIndex && subPageIndex > currentPageIndex)
        // Semantic destinations stay pending across re-layouts until an
        // explicit page turn replaces them; programmatic turns skip
        // reconfigureHosts' prepareNavigation while animating.
        let retainsSemanticDestination =
          parent.viewModel.navigationRequest?.chapterIndex == chapterIndex
          && parent.viewModel.navigationRequest?.destination.requiresFullExtent == true
        if chapterIndex == current.chapterIndex {
          // Same-chapter destination and preview hold wait until the snapshot exists.
          return TurnTarget(
            host: current,
            chapterIndex: chapterIndex,
            subPageIndex: subPageIndex,
            isCrossChapter: false,
            isForward: isForward
          )
        }
        let neighbor: EpubPageViewController?
        if nextController?.chapterIndex == chapterIndex {
          neighbor = nextController
        } else if previousController?.chapterIndex == chapterIndex {
          neighbor = previousController
        } else {
          neighbor = nil
        }
        guard
          let host = neighbor
            ?? makeChapterViewController(
              chapterIndex: chapterIndex,
              subPageIndex: subPageIndex,
              preferLastPageOnReady: preferLastPageOnReady
            )
        else { return nil }
        if !retainsSemanticDestination {
          host.prepareInteractiveDestination(preferLastPageOnReady ? .lastPage : .page(subPageIndex))
        }
        if host.currentSubPageIndex != subPageIndex, !host.awaitsFullExtent {
          host.scrollToPageIndex(subPageIndex)
        }
        return TurnTarget(
          host: host,
          chapterIndex: chapterIndex,
          subPageIndex: subPageIndex,
          isCrossChapter: true,
          isForward: isForward
        )
      }

      func commitLocation(
        chapterIndex: Int, pageIndex: Int, notify: Bool, action: ReaderNavigationAction? = nil,
        navigationID: UUID? = nil
      ) {
        let requestID = navigationID ?? currentController?.navigationID ?? parent.viewModel.navigationID
        currentChapterIndex = chapterIndex
        currentPageIndex = pageIndex
        guard notify else {
          if parent.viewModel.currentChapterIndex != chapterIndex {
            parent.viewModel.currentChapterIndex = chapterIndex
          }
          if parent.viewModel.currentPageIndex != pageIndex {
            parent.viewModel.currentPageIndex = pageIndex
          }
          return
        }
        if let action {
          guard parent.viewModel.navigationID == requestID,
            let controller = currentController, controller.chapterIndex == chapterIndex
          else {
            navigateToPendingTarget()
            reconfigureHosts()
            return
          }
          controller.finishInteractiveNavigation(action, in: parent.viewModel)
          return
        }
        Task { @MainActor in
          guard parent.viewModel.navigationID == requestID else {
            navigateToPendingTarget()
            reconfigureHosts()
            return
          }
          if let controller = currentController, controller.layout.pageCount != nil {
            controller.land(
              EpubPageLanding(
                chapterIndex: chapterIndex, pageIndex: controller.currentSubPageIndex,
                layout: controller.layout, navigationID: requestID
              ), in: parent.viewModel)
            controller.applyPendingAnchor()
          }
        }
      }

      // MARK: - Slide sessions

      /// Sets the same-chapter destination and holds the committed reading place once
      /// the turn's snapshot exists, so a failed session leaves neither behind.
      private func beginSameChapterPreview(on current: EpubPageViewController, target: TurnTarget) {
        let retainsSemanticDestination =
          parent.viewModel.navigationRequest?.chapterIndex == target.chapterIndex
          && parent.viewModel.navigationRequest?.destination.requiresFullExtent == true
        if !retainsSemanticDestination {
          current.prepareInteractiveDestination(.page(target.subPageIndex))
        }
        current.beginInteractivePreview()
      }

      private func beginSlideSession(
        direction: SlideDirection, target: TurnTarget, input: ReaderNavigationAction?
      ) -> Bool {
        let isInteractive = input != nil
        guard session == nil else { return false }
        guard let container = containerViewController, let current = currentController else { return false }
        current.clearTextSelection()
        rubberOffset = 0
        current.view.frame = container.view.bounds
        current.view.layoutIfNeeded()
        // A reused neighbor host can sit on a stale page after mid-chapter jumps.
        if target.isCrossChapter, target.host.currentSubPageIndex != target.subPageIndex {
          target.host.scrollToPageIndex(target.subPageIndex)
        }

        let overlay: UIView
        if let snapshot = current.view.snapshotView(afterScreenUpdates: false) {
          overlay = snapshot
        } else if let image = current.makeBacksideSnapshotImage() {
          overlay = UIImageView(image: image)
          overlay.contentMode = .scaleToFill
        } else {
          return false
        }
        overlay.frame = container.view.bounds
        overlay.isUserInteractionEnabled = false

        container.view.addSubview(overlay)
        let width = container.view.bounds.width

        var refreshSweep: PageRefreshSweepView?
        if usesRefresh {
          if target.isCrossChapter {
            addChildController(target.host, to: container)
            target.host.view.frame = container.view.bounds
            target.host.view.layer.zPosition = 1
            configureSlot(target.host.view, isFront: true)
            current.view.isHidden = true
            current.view.layer.zPosition = 0
            configureSlot(current.view, isFront: false)
          } else if direction == .backward || isInteractive
            || parent.viewModel.navigationRequest?.destination.requiresFullExtent != true
          {
            // Set the destination and hold the committed place only once the snapshot
            // exists, so a failed session leaves neither pending.
            beginSameChapterPreview(on: current, target: target)
            current.scrollToPageIndex(target.subPageIndex)
          }
          overlay.layer.zPosition = 2
          refreshSweep = makeRefreshSweep(for: overlay, in: container.view, direction: direction)
        } else {
          beginSlidePlacement(
            direction: direction, target: target, isInteractive: isInteractive,
            current: current, overlay: overlay, container: container, width: width
          )
        }

        session = SlideSession(
          direction: direction,
          action: input,
          navigationID: parent.viewModel.navigationID,
          target: target,
          originPage: currentPageIndex,
          overlay: overlay,
          refreshSweep: refreshSweep
        )
        return true
      }

      private func beginSlidePlacement(
        direction: SlideDirection,
        target: TurnTarget,
        isInteractive: Bool,
        current: EpubPageViewController,
        overlay: UIView,
        container: UIViewController,
        width: CGFloat
      ) {
        switch direction {
        case .forward:
          if target.isCrossChapter {
            addChildController(target.host, to: container)
            target.host.view.frame = container.view.bounds
            target.host.view.layer.zPosition = 1
            configureSlot(target.host.view, isFront: true)
            current.view.isHidden = true
            current.view.layer.zPosition = 0
            configureSlot(current.view, isFront: false)
          } else {
            if isInteractive || parent.viewModel.navigationRequest?.destination.requiresFullExtent != true {
              beginSameChapterPreview(on: current, target: target)
              current.scrollToPageIndex(target.subPageIndex)
            }
          }
          overlay.layer.zPosition = 2
          updateShadow(for: overlay, isElevated: true, offset: 0)
        case .backward:
          overlay.layer.zPosition = 1
          updateShadow(for: overlay, isElevated: false, offset: 0)
          if target.isCrossChapter {
            addChildController(target.host, to: container)
            current.view.isHidden = true
            current.view.layer.zPosition = 0
            configureSlot(current.view, isFront: false)
          } else {
            beginSameChapterPreview(on: current, target: target)
            current.scrollToPageIndex(target.subPageIndex)
          }
          target.host.view.frame = container.view.bounds.offsetBy(dx: -backwardDragSign * width, dy: 0)
          target.host.view.layer.zPosition = 2
          configureSlot(target.host.view, isFront: true)
          updateShadow(for: target.host.view, isElevated: true, offset: -backwardDragSign * width)
        }
      }

      // MARK: - Refresh sweep

      private func makeRefreshSweep(
        for overlay: UIView,
        in containerView: UIView,
        direction: SlideDirection
      ) -> PageRefreshSweepView {
        let sweep = PageRefreshSweepView()
        UIView.performWithoutAnimation {
          layoutRefreshSweep(sweep, direction: direction, size: containerView.bounds.size, progress: 0)
          overlay.mask = sweep
        }
        return sweep
      }

      private func layoutRefreshSweep(
        _ sweep: PageRefreshSweepView,
        direction: SlideDirection,
        size: CGSize,
        progress: CGFloat
      ) {
        // The sweep enters from the edge the incoming page would slide in from.
        let sign = direction == .forward ? forwardDragSign : backwardDragSign
        sweep.update(
          size: size,
          edge: sign < 0 ? .right : .left,
          polarity: .concealOutgoing,
          progress: progress
        )
      }

      private func refreshProgress(forOffset offset: CGFloat, width: CGFloat) -> CGFloat {
        guard width > 0 else { return 0 }
        return min(abs(offset) / (width * Metrics.refreshFullDragRatio), 1)
      }

      private func detachRefreshSweep(from overlay: UIView) {
        overlay.mask = nil
      }

      private func layoutSession(offset: CGFloat) {
        guard let session, let container = containerViewController else { return }
        let width = container.view.bounds.width
        if let sweep = session.refreshSweep {
          layoutRefreshSweep(
            sweep,
            direction: session.direction,
            size: container.view.bounds.size,
            progress: refreshProgress(forOffset: offset, width: width)
          )
          return
        }
        switch session.direction {
        case .forward:
          session.overlay.frame = container.view.bounds.offsetBy(dx: offset, dy: 0)
          updateShadow(for: session.overlay, isElevated: true, offset: offset)
        case .backward:
          let dx = offset - backwardDragSign * width
          session.target.host.view.frame = container.view.bounds.offsetBy(dx: dx, dy: 0)
          updateShadow(for: session.target.host.view, isElevated: true, offset: dx)
        }
      }

      private func settleSession(commit: Bool, animated: Bool) {
        guard let session, let container = containerViewController else { return }
        isAnimating = true
        let width = container.view.bounds.width

        if let sweep = session.refreshSweep {
          let size = container.view.bounds.size
          let progress: CGFloat = commit ? 1 : 0
          guard animated else {
            layoutRefreshSweep(sweep, direction: session.direction, size: size, progress: progress)
            finishSlideSession(commit: commit)
            return
          }
          UIView.animate(
            withDuration: Metrics.animationDuration,
            delay: 0,
            options: [.curveEaseInOut]
          ) {
            self.layoutRefreshSweep(sweep, direction: session.direction, size: size, progress: progress)
          } completion: { _ in
            self.finishSlideSession(commit: commit)
          }
          return
        }

        let targetFrame: CGRect
        let shadowedView: UIView
        let shadowOffset: CGFloat
        switch (session.direction, commit) {
        case (.forward, true):
          targetFrame = container.view.bounds.offsetBy(dx: forwardDragSign * width, dy: 0)
          shadowedView = session.overlay
          shadowOffset = forwardDragSign * width
        case (.forward, false):
          targetFrame = container.view.bounds
          shadowedView = session.overlay
          shadowOffset = 0
        case (.backward, true):
          targetFrame = container.view.bounds
          shadowedView = session.target.host.view
          shadowOffset = 0
        case (.backward, false):
          targetFrame = container.view.bounds.offsetBy(dx: -backwardDragSign * width, dy: 0)
          shadowedView = session.target.host.view
          shadowOffset = -backwardDragSign * width
        }

        let finish = {
          self.finishSlideSession(commit: commit)
        }
        guard animated else {
          shadowedView.frame = targetFrame
          updateShadow(for: shadowedView, isElevated: true, offset: shadowOffset)
          finish()
          return
        }
        UIView.animate(
          withDuration: Metrics.animationDuration,
          delay: 0,
          options: [.curveEaseOut]
        ) {
          shadowedView.frame = targetFrame
          self.updateShadow(for: shadowedView, isElevated: true, offset: shadowOffset)
        } completion: { _ in
          finish()
        }
      }

      private func finishSlideSession(commit: Bool) {
        guard let session, let container = containerViewController else { return }
        let target = session.target

        if commit {
          detachRefreshSweep(from: session.overlay)
          session.overlay.removeFromSuperview()
          self.session = nil
          if session.action != nil {
            target.host.prepareInteractiveDestination(target.destination)
          }
          if target.isCrossChapter {
            installDeck(
              around: target.host,
              chapterIndex: target.chapterIndex,
              subPageIndex: target.subPageIndex
            )
          } else {
            resetCurrentPresentation()
            prepareNeighbors(
              chapterIndex: target.chapterIndex,
              subPageIndex: target.subPageIndex
            )
          }
          isAnimating = false
          commitLocation(
            chapterIndex: target.chapterIndex,
            pageIndex: target.subPageIndex,
            notify: true,
            action: session.action,
            navigationID: session.navigationID
          )
        } else {
          self.session = nil
          isAnimating = false
          let overlay = session.overlay
          let resetPresentation = {
            if let current = self.currentController {
              current.view.frame = container.view.bounds
              current.view.isHidden = false
              current.view.layer.zPosition = 1
              self.configureSlot(current.view, isFront: true)
              self.updateShadow(for: current.view, isElevated: true, offset: 0)
            }
            self.detachRefreshSweep(from: overlay)
            overlay.removeFromSuperview()
            if self.parent.viewModel.navigationID != session.navigationID {
              self.navigateToPendingTarget()
              self.reconfigureHosts()
            }
          }
          if target.isCrossChapter {
            if target.host === nextController || target.host === previousController {
              target.host.view.layer.zPosition = 0
              target.host.view.frame = container.view.bounds
              self.configureSlot(target.host.view, isFront: false)
            } else {
              removeChildController(target.host, from: container)
            }
          }
          if target.isCrossChapter {
            resetPresentation()
          } else if let current = currentController {
            // The live view still shows the target page; restore it only after the scroll-back lands.
            current.releaseInteractivePreview(committed: false)
            current.scrollToPageIndex(session.originPage, completion: resetPresentation)
          } else {
            resetPresentation()
          }
        }
      }

      private func resetCurrentPresentation() {
        guard let container = containerViewController, let current = currentController else { return }
        current.view.frame = container.view.bounds
        current.view.isHidden = false
        current.view.layer.zPosition = 1
        configureSlot(current.view, isFront: true)
        updateShadow(for: current.view, isElevated: true, offset: 0)
      }

      func animateTransition(to target: TurnTarget) {
        let direction: SlideDirection = target.isForward ? .forward : .backward
        guard beginSlideSession(direction: direction, target: target, input: nil) else {
          installDeck(
            around: target.host,
            chapterIndex: target.chapterIndex,
            subPageIndex: target.subPageIndex
          )
          commitLocation(
            chapterIndex: target.chapterIndex,
            pageIndex: target.subPageIndex,
            notify: true
          )
          return
        }
        settleSession(commit: true, animated: true)
      }

      func handleContainerLayout() {
        guard let container = containerViewController else { return }
        let size = container.view.bounds.size
        guard size.width > 0, size.height > 0, size != lastLayoutSize else { return }
        lastLayoutSize = size
        if session != nil {
          settleSession(commit: false, animated: false)
        }
        guard let current = currentController else { return }
        current.view.frame = container.view.bounds
        nextController?.view.frame = container.view.bounds
        previousController?.view.frame = container.view.bounds
      }

      private func updateShadow(for view: UIView?, isElevated: Bool, offset: CGFloat) {
        guard let view else { return }
        guard isElevated else {
          view.layer.shadowOpacity = 0
          return
        }

        let isMoving = abs(offset) > Metrics.cancelThreshold
        view.layer.shadowColor = UIColor.black.cgColor
        view.layer.shadowOpacity = isMoving ? Metrics.movingShadowOpacity : Metrics.idleShadowOpacity
        view.layer.shadowRadius = isMoving ? Metrics.movingShadowRadius : Metrics.idleShadowRadius
        view.layer.shadowOffset = CGSize(
          width: isMoving ? (offset < 0 ? Metrics.movingShadowOffset : -Metrics.movingShadowOffset) : 0,
          height: Metrics.idleShadowOffset
        )
      }

      // MARK: - Gestures

      @objc func handlePan(_ recognizer: UIPanGestureRecognizer) {
        guard !isAnimating else { return }
        guard let view = recognizer.view else { return }

        switch recognizer.state {
        case .began:
          panAction = ReaderNavigationAction()
          currentController?.clearTextSelection()
          parent.viewModel.setControlsVisible(false)
        case .changed:
          let translation = recognizer.translation(in: view)
          handlePanChanged(translation: translation, viewWidth: view.bounds.width)
        case .ended:
          guard let input = panAction else { return }
          panAction = nil
          let translation = recognizer.translation(in: view)
          let velocity = recognizer.velocity(in: view)
          handlePanEnded(input: input, translation: translation, velocity: velocity, viewWidth: view.bounds.width)
        case .cancelled, .failed:
          panAction = nil
          cancelPan()
        default:
          break
        }
      }

      private func handlePanChanged(translation: CGPoint, viewWidth: CGFloat) {
        guard let input = panAction, currentController != nil else { return }
        guard abs(translation.x) > abs(translation.y) + Metrics.directionalDragBias else { return }
        guard abs(translation.x) > Metrics.minimumDragDistance else { return }

        if var session {
          let clamped = clampSessionOffset(
            translation.x,
            direction: session.direction,
            viewWidth: viewWidth
          )
          session.offset = clamped
          self.session = session
          layoutSession(offset: clamped)
          return
        }

        let directionOffset = pageTurnDirectionOffset(for: translation.x)
        let direction: SlideDirection = directionOffset == 1 ? .forward : .backward
        guard let target = dragTarget(direction: direction) else {
          rubberOffset = translation.x * Metrics.overscrollResistance
          layoutRubberband()
          return
        }
        if beginSlideSession(direction: direction, target: target, input: input) {
          let clamped = clampSessionOffset(translation.x, direction: direction, viewWidth: viewWidth)
          session?.offset = clamped
          layoutSession(offset: clamped)
        } else {
          rubberOffset = translation.x * Metrics.overscrollResistance
          layoutRubberband()
        }
      }

      private func handlePanEnded(
        input: ReaderNavigationAction, translation: CGPoint, velocity: CGPoint, viewWidth: CGFloat
      ) {
        guard abs(translation.x) > abs(translation.y) + Metrics.directionalDragBias else {
          cancelPan()
          return
        }

        let shouldCommit =
          abs(translation.x) > viewWidth * Metrics.commitDistanceRatio
          || abs(velocity.x) > Metrics.commitVelocityThreshold

        if session != nil {
          settleSession(commit: shouldCommit, animated: true)
          return
        }

        let openedEndPage =
          shouldCommit && pageTurnDirectionOffset(for: translation.x) == 1 && isAtLastPage()
          && openEndPage(input)
        if !openedEndPage, abs(rubberOffset) > Metrics.boundaryFeedbackMinimumOffset {
          // A rubber-banded drag with no page to land on is a boundary hit.
          HapticFeedback.light()
        }
        if abs(rubberOffset) > Metrics.cancelThreshold {
          isAnimating = true
          UIView.animate(
            withDuration: Metrics.animationDuration,
            delay: 0,
            options: [.curveEaseOut]
          ) {
            self.currentController?.view.frame = self.containerViewController?.view.bounds ?? .zero
            self.updateShadow(for: self.currentController?.view, isElevated: true, offset: 0)
          } completion: { _ in
            self.rubberOffset = 0
            self.isAnimating = false
          }
        } else {
          cancelPan()
        }
      }

      private func cancelPan() {
        if session != nil {
          settleSession(commit: false, animated: true)
          return
        }
        rubberOffset = 0
        resetCurrentPresentation()
      }

      private func layoutRubberband() {
        guard let container = containerViewController else { return }
        currentController?.view.frame = container.view.bounds.offsetBy(dx: rubberOffset, dy: 0)
        updateShadow(for: currentController?.view, isElevated: true, offset: rubberOffset)
      }

      private func dragTarget(direction: SlideDirection) -> TurnTarget? {
        guard let current = currentController else { return nil }
        let chapterIndex = current.chapterIndex
        let subPageIndex = currentPageIndex
        switch direction {
        case .forward:
          guard let target = nextPageTarget(chapterIndex: chapterIndex, subPageIndex: subPageIndex)
          else { return nil }
          if target.chapterIndex == chapterIndex {
            return TurnTarget(
              host: current,
              chapterIndex: chapterIndex,
              subPageIndex: target.subPageIndex,
              isCrossChapter: false,
              isForward: true
            )
          }
          let host =
            nextController
            ?? makeChapterViewController(
              chapterIndex: target.chapterIndex,
              subPageIndex: target.subPageIndex,
              preferLastPageOnReady: target.preferLastPage
            )
          guard let host else { return nil }
          return TurnTarget(
            host: host,
            chapterIndex: target.chapterIndex,
            subPageIndex: target.subPageIndex,
            isCrossChapter: true,
            isForward: true
          )
        case .backward:
          guard let target = previousPageTarget(chapterIndex: chapterIndex, subPageIndex: subPageIndex)
          else { return nil }
          if target.chapterIndex == chapterIndex {
            return TurnTarget(
              host: current,
              chapterIndex: chapterIndex,
              subPageIndex: target.subPageIndex,
              isCrossChapter: false,
              isForward: false
            )
          }
          let host =
            previousController
            ?? makeChapterViewController(
              chapterIndex: target.chapterIndex,
              subPageIndex: target.subPageIndex,
              preferLastPageOnReady: target.preferLastPage
            )
          guard let host else { return nil }
          return TurnTarget(
            host: host,
            chapterIndex: target.chapterIndex,
            subPageIndex: target.subPageIndex,
            isCrossChapter: true,
            isForward: false
          )
        }
      }

      private func pageTurnDirectionOffset(for translationX: CGFloat) -> Int {
        translationX * forwardDragSign > 0 ? 1 : -1
      }

      private func clampSessionOffset(
        _ translationX: CGFloat,
        direction: SlideDirection,
        viewWidth: CGFloat
      ) -> CGFloat {
        guard viewWidth > 0 else { return 0 }
        switch direction {
        case .forward:
          return forwardDragSign * min(max(0, translationX * forwardDragSign), viewWidth)
        case .backward:
          return backwardDragSign * min(max(0, translationX * backwardDragSign), viewWidth)
        }
      }

      // MARK: - Tap Handling

      @objc func handleTap(_ recognizer: WebPubTapGestureRecognizer) {
        guard !isAnimating else { return }
        if let current = currentController {
          let point = current.view.convert(recognizer.location(in: recognizer.view), from: recognizer.view)
          if current.handleTextSelectionTap(at: point) { return }
          if let input = recognizer.tapInput, current.handleLinkTap(at: point, input: input) { return }
        }
        let location = recognizer.location(in: recognizer.view)
        let size = recognizer.view?.bounds.size ?? .zero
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
          guard let self, let step = self.parent.viewModel.pageTurnStep(for: action) else { return }
          if step > 0 {
            if self.isAtLastPage() {
              self.openEndPage(input)
            } else {
              self.parent.viewModel.goToNextPage(input)
            }
          } else {
            self.parent.viewModel.goToPreviousPage(input)
          }
        }
      }

      @objc func handleLongPress(_ recognizer: UILongPressGestureRecognizer) {
        guard parent.renderingEngine == .coreText else {
          guard recognizer.state == .began, !isAnimating, let target = prefetchedImageTarget else { return }
          HapticFeedback.light()
          parent.viewModel.presentImageViewer(target)
          return
        }
        guard let current = currentController, let containerView = recognizer.view else { return }
        let point = current.view.convert(recognizer.location(in: containerView), from: containerView)
        switch recognizer.state {
        case .began:
          guard !isAnimating else { return }
          if let target = prefetchedImageTarget {
            current.clearTextSelection()
            HapticFeedback.light()
            parent.viewModel.presentImageViewer(target)
          } else {
            current.beginTextSelection(at: point)
          }
        case .changed:
          current.updateTextSelection(at: point)
        case .ended, .cancelled, .failed:
          current.endTextSelectionGesture()
        default:
          break
        }
      }

      private func tapReadingDirection() -> ReadingDirection {
        switch parent.viewModel.publicationReadingProgression {
        case .rtl:
          return .rtl
        case .ttb, .btt:
          return .vertical
        case .ltr, .auto, .none:
          return .ltr
        }
      }

      private func isAtLastPage() -> Bool {
        guard let current = currentController else { return false }
        let lastChapterIndex = parent.viewModel.chapterCount - 1
        guard current.chapterIndex == lastChapterIndex else { return false }
        let storedCount = parent.viewModel.chapterPageCount(at: lastChapterIndex) ?? 1
        let pageCount = max(storedCount, current.totalPagesInChapter)
        return currentPageIndex >= pageCount - 1
      }

      /// Until its layout is done, the last chapter counts as a single page, so
      /// ending the book there would mark it as finished too early. A pending
      /// navigation must land first as well, or saving the finished state is
      /// rejected while the request is still in flight.
      @discardableResult
      private func openEndPage(_ input: ReaderNavigationAction) -> Bool {
        // A failed layout also reports a page count, so require real content.
        guard currentController?.layout.isContent == true,
          parent.viewModel.navigationRequest == nil
        else { return false }
        parent.onEndReached(input)
        return true
      }

      // MARK: - UIGestureRecognizerDelegate

      func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
        if currentController?.isTextSelectionGestureActive == true { return false }
        if gestureRecognizer === tapRecognizer {
          return true
        }
        if gestureRecognizer === longPressRecognizer {
          guard !isAnimating else { return false }
          if prefetchedImageTarget != nil { return true }
          guard parent.renderingEngine == .coreText, let current = currentController,
            let containerView = gestureRecognizer.view
          else { return false }
          let point = current.view.convert(gestureRecognizer.location(in: containerView), from: containerView)
          return current.canBeginTextSelection(at: point)
        }

        guard gestureRecognizer === panRecognizer else { return true }
        guard !isAnimating else { return false }

        guard let pan = gestureRecognizer as? UIPanGestureRecognizer else { return true }
        let velocity = pan.velocity(in: pan.view)
        return abs(velocity.x) > abs(velocity.y) + 12
      }

      func gestureRecognizer(
        _ gestureRecognizer: UIGestureRecognizer,
        shouldRecognizeSimultaneouslyWith otherGestureRecognizer: UIGestureRecognizer
      ) -> Bool {
        if isSelectionHandlePan(gestureRecognizer) || isSelectionHandlePan(otherGestureRecognizer) {
          return false
        }
        return currentController?.isTextSelectionGestureActive != true
      }

      private func isSelectionHandlePan(_ recognizer: UIGestureRecognizer) -> Bool {
        currentController?.textSelectionHandlePans.contains { $0 === recognizer } == true
      }

      func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
        if let view = touch.view, view is UIControl {
          return false
        }
        if gestureRecognizer === tapRecognizer, let current = currentController {
          current.noteTextSelectionTouchBegan(at: touch.location(in: current.view))
        }
        // Handle touches belong solely to the handle's pan; declining them at
        // touch-down keeps page turns and new selections out of the way without
        // depending on when each chapter host loads its renderer.
        if gestureRecognizer !== tapRecognizer, touch.view is CoreTextSelectionHandleView {
          return false
        }
        return true
      }

      func gestureRecognizer(
        _ gestureRecognizer: UIGestureRecognizer,
        shouldRequireFailureOf otherGestureRecognizer: UIGestureRecognizer
      ) -> Bool {
        let typeName = String(describing: type(of: otherGestureRecognizer))
        return typeName.contains("Parallax")
          || typeName.contains("ZoomTransition")
          || typeName.contains("ScreenEdgePan")
          || typeName.contains("FullPageSwipe")
          || typeName == "_UIContentSwipeDismissGestureRecognizer"
      }
    }
  }
#endif
