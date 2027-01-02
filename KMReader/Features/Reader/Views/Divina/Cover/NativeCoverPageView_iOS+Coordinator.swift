#if os(iOS) || os(tvOS)
  import SwiftUI
  import UIKit

  extension NativeCoverPageView {
    @MainActor
    final class Coordinator: NSObject, UIGestureRecognizerDelegate, NativePagedPagePresentationHost,
      PanelZoomCommandHandling
    {
      private enum TransitionAnimationKind {
        case gesture
        case tapNavigation
      }

      private var parent: NativeCoverPageView
      private weak var containerView: NativeCoverContainerView?
      private let pagePresentationCoordinator = NativePagedPagePresentationCoordinator()

      private var deckState = NativeCoverDeckState()
      private var transitionDirection: Int?
      private var dragOffset: CGFloat = 0
      /// Fade alpha or refresh sweep position of the incoming page, 0...1.
      private var blendProgress: CGFloat = 0
      private let refreshMaskView = PageRefreshSweepView()
      private var isAnimatingTransition = false
      private var transitionToken = 0
      private var lastViewportSize: CGSize = .zero
      private var postTransitionTask: Task<Void, Never>?
      private var panRecognizer: UIPanGestureRecognizer?
      private var singleTapRecognizer: UITapGestureRecognizer?
      private var doubleTapRecognizer: UITapGestureRecognizer?

      init(_ parent: NativeCoverPageView) {
        self.parent = parent
        super.init()
        pagePresentationCoordinator.host = self
      }

      func attach(to containerView: NativeCoverContainerView) {
        self.containerView = containerView
        containerView.backgroundColor = UIColor(parent.renderConfig.readerBackground.color)
        attachPanRecognizerIfNeeded(to: containerView)
        attachTapRecognizersIfNeeded(to: containerView)
      }

      func update(from parent: NativeCoverPageView) {
        self.parent = parent
        pagePresentationCoordinator.update(viewModel: parent.viewModel)
        containerView?.backgroundColor = UIColor(parent.renderConfig.readerBackground.color)
        applyPanRecognizerState()
        applyDoubleTapRecognizerState()

        if deckState.currentItem == nil {
          syncCurrentItemFromViewModel(force: true)
        } else if !isAnimatingTransition {
          syncCurrentItemFromViewModel()
          if parent.viewModel.navigationTarget != nil {
            processNavigationTarget()
          } else {
            syncSlotContent()
            updateSlotLayout()
          }
        }

        pagePresentationCoordinator.flushIfPossible()
      }

      /// Runs the pending navigation command. Commands that arrive during a
      /// transition wait in the view model, so every transition ends by calling
      /// this: nothing else is guaranteed to trigger another `update`.
      private func processNavigationTarget() {
        guard !isAnimatingTransition, let navigationTarget = parent.viewModel.navigationTarget else { return }
        // While the user is actively panning, discard tap-initiated navigation.
        // `isAnimatingTransition` only covers the post-pan commit/cancel animation;
        // during the pan itself it is false, so an unguarded tap would call
        // `commitTransition` mid-drag and override the user's gesture.
        if isUserPanning {
          clearNavigationTargetIfMatching(navigationTarget)
        } else {
          handleNavigationTarget(navigationTarget)
        }
      }

      /// Ends a drag or cancelled transition and immediately runs any command
      /// that arrived while the gesture or animation was in flight.
      private func settleDragAndProcessNavigation() {
        resetDragStateImmediately()
        processNavigationTarget()
      }

      func teardown() {
        parent.panelZoomController.clearTarget(self)
        // Invalidate any in-flight transition so a pending animation completion
        // cannot commit into the shared view model after the rebuild.
        transitionToken += 1
        transitionDirection = nil
        isAnimatingTransition = false
        postTransitionTask?.cancel()
        postTransitionTask = nil
        if let panRecognizer {
          panRecognizer.view?.removeGestureRecognizer(panRecognizer)
        }
        if let singleTapRecognizer {
          singleTapRecognizer.view?.removeGestureRecognizer(singleTapRecognizer)
        }
        if let doubleTapRecognizer {
          doubleTapRecognizer.view?.removeGestureRecognizer(doubleTapRecognizer)
        }
        panRecognizer = nil
        singleTapRecognizer = nil
        doubleTapRecognizer = nil
        pagePresentationCoordinator.teardown()
        containerView = nil
      }

      func handleContainerLayout() {
        guard let containerView else { return }
        let newSize = containerView.bounds.size
        guard newSize != .zero else { return }
        let sizeChanged = newSize != lastViewportSize
        lastViewportSize = newSize
        if sizeChanged && isUserPanning {
          // A viewport change (rotation) distorts the pan recognizer's
          // translation; cancel an in-flight drag instead of letting it commit
          // against a coordinate space that no longer applies.
          resetDragStateImmediately()
        }
        if sizeChanged && !isAnimatingTransition {
          syncSlotContent()
        }
        updateSlotLayout()
        parent.panelZoomController.targetDidLayout()
        pagePresentationCoordinator.flushIfPossible()
      }

      // MARK: - Panel mode zoom (driven by PanelZoomController on the front slot)

      var canReceivePanelZoomCommands: Bool {
        frontSlotView?.canReceivePanelZoomCommands == true
      }

      @discardableResult
      func zoomToPanelRect(_ rect: PanelRect, animated: Bool) -> Bool {
        guard canReceivePanelZoomCommands else { return false }
        frontSlotView?.zoomToPanelRect(rect, animated: animated)
        return true
      }

      @discardableResult
      func resetPanelZoomToFit(animated: Bool, completion: (() -> Void)?) -> Bool {
        guard canReceivePanelZoomCommands else { return false }
        frontSlotView?.resetPanelZoomToFit(animated: animated, completion: completion)
        return true
      }

      private var frontSlotView: NativeCoverSlotView? {
        guard let containerView else { return nil }
        let slots = containerView.slotViews
        guard slots.indices.contains(deckState.frontSlotIndex) else { return nil }
        return slots[deckState.frontSlotIndex]
      }

      func hasVisiblePagePresentationContent() -> Bool {
        guard let containerView else { return false }
        return containerView.slotViews.contains(where: { !$0.isHidden && $0.item != nil })
      }

      func applyPagePresentationInvalidation(_ invalidation: ReaderPagePresentationInvalidation) {
        guard let containerView else { return }

        switch invalidation {
        case .all, .mangaTranslation:
          containerView.slotViews.forEach { slotView in
            guard slotView.item != nil else { return }
            slotView.refreshContent()
          }
        case .pages(let pageIDs):
          containerView.slotViews.forEach { slotView in
            guard slotView.containsAny(pageIDs: pageIDs) else { return }
            slotView.refreshContent()
          }
        }
      }

      private var panAction: ReaderNavigationAction?

      @objc private func handlePan(_ recognizer: UIPanGestureRecognizer) {
        guard let containerView else { return }
        switch recognizer.state {
        case .began:
          panAction = ReaderNavigationAction()
        case .changed:
          handlePanChanged(translation: recognizer.translation(in: containerView))
        case .ended:
          handlePanEnded(
            translation: recognizer.translation(in: containerView),
            velocity: recognizer.velocity(in: containerView)
          )
        case .cancelled, .failed:
          settleDragAndProcessNavigation()
        default:
          break
        }
      }

      private func attachPanRecognizerIfNeeded(to containerView: NativeCoverContainerView) {
        #if os(iOS) || os(macOS)
          if panRecognizer?.view === containerView {
            return
          }

          if let panRecognizer {
            panRecognizer.view?.removeGestureRecognizer(panRecognizer)
          }

          let panRecognizer = UIPanGestureRecognizer(target: self, action: #selector(handlePan(_:)))
          panRecognizer.maximumNumberOfTouches = 1
          panRecognizer.cancelsTouchesInView = false
          panRecognizer.delegate = self
          containerView.addGestureRecognizer(panRecognizer)
          self.panRecognizer = panRecognizer
          applyPanRecognizerState()
        #endif
      }

      private func attachTapRecognizersIfNeeded(to containerView: NativeCoverContainerView) {
        if singleTapRecognizer?.view === containerView,
          doubleTapRecognizer?.view === containerView
        {
          return
        }

        if let singleTapRecognizer {
          singleTapRecognizer.view?.removeGestureRecognizer(singleTapRecognizer)
        }
        if let doubleTapRecognizer {
          doubleTapRecognizer.view?.removeGestureRecognizer(doubleTapRecognizer)
        }
        let singleTapRecognizer = ReaderTapGestureRecognizer(target: self, action: #selector(handleSingleTap(_:)))
        singleTapRecognizer.numberOfTapsRequired = 1
        singleTapRecognizer.cancelsTouchesInView = false
        singleTapRecognizer.delegate = self
        containerView.addGestureRecognizer(singleTapRecognizer)

        let doubleTapRecognizer = UITapGestureRecognizer(target: self, action: #selector(handleDoubleTap(_:)))
        doubleTapRecognizer.numberOfTapsRequired = 2
        doubleTapRecognizer.cancelsTouchesInView = false
        doubleTapRecognizer.delegate = self
        singleTapRecognizer.require(toFail: doubleTapRecognizer)
        if let panRecognizer {
          singleTapRecognizer.require(toFail: panRecognizer)
        }
        containerView.addGestureRecognizer(doubleTapRecognizer)

        self.singleTapRecognizer = singleTapRecognizer
        self.doubleTapRecognizer = doubleTapRecognizer
        applyDoubleTapRecognizerState()
      }

      private func applyPanRecognizerState() {
        #if os(iOS) || os(macOS)
          guard let panRecognizer else { return }
          let wasEnabled = panRecognizer.isEnabled
          let shouldEnable = !parent.viewModel.isZoomed && !isAnimatingTransition
          guard wasEnabled != shouldEnable else { return }
          let previousState = panRecognizer.state
          panRecognizer.isEnabled = shouldEnable
          if wasEnabled && !shouldEnable && (previousState == .began || previousState == .changed) {
            resetDragStateImmediately()
          }
        #endif
      }

      private func applyDoubleTapRecognizerState() {
        doubleTapRecognizer?.isEnabled =
          !parent.renderConfig.panelMode && parent.renderConfig.doubleTapZoomMode.isEnabled
      }

      private var currentItem: ReaderViewItem? {
        deckState.currentItem
      }

      private var isBlendTransition: Bool {
        parent.transitionKind.blendsInPlace
      }

      private var isRefreshTransition: Bool {
        parent.transitionKind.isRefresh
      }

      private var blendFullDragRatio: CGFloat {
        isRefreshTransition ? TransitionMetrics.refreshFullDragRatio : TransitionMetrics.fadeFullDragRatio
      }

      private var isUserPanning: Bool {
        guard let panRecognizer else { return false }
        switch panRecognizer.state {
        case .began, .changed:
          return true
        default:
          return false
        }
      }

      private var pendingTargetItem: ReaderViewItem? {
        guard let transitionDirection else { return nil }
        return transitionDirection == 1 ? deckState.nextItem : deckState.previousItem
      }

      private var tapNavigationTransitionDuration: Double {
        max(parent.tapNavigationAnimationDuration, 0)
      }

      private var gestureTransitionDuration: Double {
        TransitionMetrics.gestureAnimationDuration
      }

      private var primaryExtent: CGFloat {
        guard let containerView else { return 1 }
        let size = containerView.bounds.size
        return max(parent.mode.isVertical ? size.height : size.width, 1)
      }

      private var isCurrentItemValid: Bool {
        guard let currentItem else { return false }
        return parent.viewModel.viewItemIndex(for: currentItem) != nil
      }

      private func syncCurrentItemFromViewModel(force: Bool = false) {
        let resolved = parent.viewModel.currentViewItem() ?? parent.viewModel.viewItems.first
        if !force,
          let resolved,
          let currentItem,
          resolved == currentItem,
          isCurrentItemValid,
          transitionDirection == nil
        {
          deckState.updateAdjacentSlots(around: resolved, viewModel: parent.viewModel)
          syncSlotContent()
          updateSlotLayout()
          return
        }

        if let resolved, let currentItem, resolved == currentItem {
          deckState.updateAdjacentSlots(around: resolved, viewModel: parent.viewModel)
          transitionDirection = nil
          dragOffset = 0
          blendProgress = 0
          syncSlotContent()
          updateSlotLayout()
          if force {
            applyCurrentItem(resolved)
          }
          return
        }

        guard let resolved else {
          deckState.reset()
          transitionDirection = nil
          dragOffset = 0
          blendProgress = 0
          syncSlotContent()
          updateSlotLayout()
          postTransitionTask?.cancel()
          postTransitionTask = nil
          return
        }

        deckState.rebuild(around: resolved, viewModel: parent.viewModel)
        transitionDirection = nil
        dragOffset = 0
        blendProgress = 0
        syncSlotContent()
        updateSlotLayout()
        applyCurrentItem(resolved)
      }

      private func resolveNavigationTarget(_ target: ReaderPositionAnchor) -> ReaderPositionAnchor? {
        parent.viewModel.matchingPositionAnchor(for: target)
      }

      private func clearNavigationTargetIfMatching(_ target: ReaderPositionAnchor) {
        parent.viewModel.clearNavigationTarget(matching: target)
      }

      private func handleNavigationTarget(_ target: ReaderPositionAnchor) {
        guard let targetAnchor = resolveNavigationTarget(target),
          let targetItem = targetAnchor.item
        else {
          clearNavigationTargetIfMatching(target)
          return
        }

        guard let currentItem else {
          deckState.rebuild(around: targetItem, viewModel: parent.viewModel)
          syncSlotContent()
          updateSlotLayout()
          clearNavigationTargetIfMatching(target)
          applyCurrentPosition(targetAnchor)
          return
        }

        guard let currentIndex = parent.viewModel.viewItemIndex(for: currentItem),
          let targetIndex = parent.viewModel.viewItemIndex(for: targetItem)
        else {
          clearNavigationTargetIfMatching(target)
          return
        }

        guard targetIndex != currentIndex else {
          alignCurrentWholeSpread(with: targetAnchor, animated: tapNavigationTransitionDuration > 0)
          clearNavigationTargetIfMatching(target)
          applyCurrentPosition(targetAnchor)
          return
        }

        if abs(targetIndex - currentIndex) == 1 {
          dragOffset = 0
          blendProgress = 0
          commitTransition(
            to: targetItem,
            positionAnchor: targetAnchor,
            navigationTarget: target,
            animation: .tapNavigation
          )
        } else {
          deckState.rebuild(around: targetItem, viewModel: parent.viewModel)
          transitionDirection = nil
          dragOffset = 0
          blendProgress = 0
          syncSlotContent()
          updateSlotLayout()
          clearNavigationTargetIfMatching(target)
          applyCurrentPosition(targetAnchor)
        }
      }

      private func handlePanChanged(translation: CGPoint) {
        guard !parent.viewModel.isZoomed else { return }
        guard !isAnimatingTransition else { return }
        guard let currentItem else { return }
        guard isPrimaryDirectionalDrag(translation) else { return }

        let primary = primaryTranslation(from: translation)
        guard abs(primary) > TransitionMetrics.minimumDragDistance else { return }

        let directionOffset = adjacentOffset(for: primary)
        guard let targetItem = parent.viewModel.adjacentViewItem(from: currentItem, offset: directionOffset) else {
          dragOffset = primary * TransitionMetrics.overscrollResistance
          blendProgress = 0
          transitionDirection = nil
          updateSlotLayout()
          return
        }

        transitionDirection = directionOffset
        deckState.prepareTransitionTarget(targetItem, direction: directionOffset)
        syncSlotContent()
        if isBlendTransition {
          dragOffset = 0
          blendProgress = min(
            max(abs(primary) / (primaryExtent * blendFullDragRatio), 0),
            1
          )
        } else {
          blendProgress = 0
          if directionOffset == 1 {
            dragOffset = primary
          } else {
            dragOffset = backwardInteractiveOffset(for: primary)
          }
        }
        updateSlotLayout()
      }

      private func handlePanEnded(translation: CGPoint, velocity: CGPoint) {
        guard !parent.viewModel.isZoomed else {
          settleDragAndProcessNavigation()
          return
        }
        guard !isAnimatingTransition else { return }
        guard isPrimaryDirectionalDrag(translation) else {
          settleDragAndProcessNavigation()
          return
        }

        guard pendingTargetItem != nil else {
          if abs(dragOffset) > TransitionMetrics.boundaryFeedbackMinimumOffset {
            // A rubber-banded drag with no page to land on is a boundary hit.
            HapticFeedback.light()
            cancelDragWithAnimation()
          } else if abs(dragOffset) > TransitionMetrics.cancelThreshold {
            cancelDragWithAnimation()
          } else {
            settleDragAndProcessNavigation()
          }
          return
        }

        let primary = primaryTranslation(from: translation)
        let primaryVelocity = primaryVelocity(from: velocity)
        let shouldCommit =
          abs(primary) > primaryExtent * TransitionMetrics.commitDistanceRatio
          || abs(primaryVelocity) > TransitionMetrics.commitVelocityThreshold

        if shouldCommit {
          commitCurrentDrag()
        } else {
          cancelDragWithAnimation()
        }
      }

      private func commitCurrentDrag() {
        guard let targetItem = pendingTargetItem else {
          cancelDragWithAnimation()
          return
        }
        let anchor = ReaderPositionAnchor(
          action: panAction, item: targetItem, focusedPageID: targetItem.pageID,
          preferredSplitPart: targetItem.preferredSplitPart(preserving: parent.viewModel.captureCurrentPositionAnchor())
        )
        commitTransition(to: targetItem, positionAnchor: anchor, animation: .gesture)
      }

      private func commitTransition(
        to targetItem: ReaderViewItem,
        positionAnchor: ReaderPositionAnchor,
        navigationTarget: ReaderPositionAnchor? = nil,
        animation: TransitionAnimationKind
      ) {
        guard let currentItem,
          let currentIndex = parent.viewModel.viewItemIndex(for: currentItem),
          let targetIndex = parent.viewModel.viewItemIndex(for: targetItem)
        else {
          // The item list was rebuilt underneath an in-flight transition (e.g. an
          // orientation flip changed single/dual layout). A stale target can still
          // match an `.end` item by identity and skip the reader to the volume
          // transition, so discard the transition and re-sync from the committed
          // position instead of completing it.
          if let navigationTarget {
            clearNavigationTargetIfMatching(navigationTarget)
          }
          resetDragStateImmediately()
          syncCurrentItemFromViewModel(force: true)
          processNavigationTarget()
          return
        }

        let direction = targetIndex > currentIndex ? 1 : -1
        transitionDirection = direction
        deckState.prepareTransitionTarget(targetItem, direction: direction)
        syncSlotContent()

        isAnimatingTransition = true
        transitionToken += 1
        let token = transitionToken
        let duration = transitionDuration(for: animation)

        if isBlendTransition {
          dragOffset = 0
          prepareBlendStartIfNeeded()
          animateBlendProgress(to: 1, duration: duration, token: token) {
            self.completeTransition(
              to: targetItem,
              positionAnchor: positionAnchor,
              navigationTarget: navigationTarget
            )
          }
          return
        }

        let directionSign = transitionDirectionSign(from: currentIndex, to: targetIndex)
        let endOffset = directionSign * primaryExtent

        if targetIndex > currentIndex {
          updateSlotLayout()
          animateDragOffset(to: endOffset, duration: duration, token: token) {
            self.completeTransition(
              to: targetItem,
              positionAnchor: positionAnchor,
              navigationTarget: navigationTarget
            )
          }
        } else {
          if abs(dragOffset) < TransitionMetrics.cancelThreshold {
            dragOffset = backwardStartOffset(for: directionSign)
            updateSlotLayout()
            if let containerView {
              containerView.layoutIfNeeded()
              CATransaction.flush()
            }
          }
          animateDragOffset(to: 0, duration: duration, token: token) {
            self.completeTransition(
              to: targetItem,
              positionAnchor: positionAnchor,
              navigationTarget: navigationTarget
            )
          }
        }
      }

      private func completeTransition(
        to targetItem: ReaderViewItem,
        positionAnchor: ReaderPositionAnchor,
        navigationTarget: ReaderPositionAnchor?
      ) {
        let direction = transitionDirection ?? 1
        deckState.rotateAfterCommit(
          to: targetItem,
          direction: direction,
          viewModel: parent.viewModel
        )
        transitionDirection = nil
        dragOffset = 0
        blendProgress = 0
        isAnimatingTransition = false
        syncSlotContent()
        updateSlotLayout()
        applyCurrentPosition(positionAnchor)
        if let navigationTarget {
          clearNavigationTargetIfMatching(navigationTarget)
        }
        applyPanRecognizerState()
        // A freshly committed page is never zoomed. Clear any stale scale left on
        // a slot that was zoomed while the transition animation was in flight
        // (the animation allows user interaction), then reconcile the shared zoom
        // flag so the tap zones, controls, and pan recognizer re-enable.
        containerView?.slotViews.forEach { $0.forceResetZoom() }
        parent.viewModel.isZoomed = false
        if navigationTarget != nil {
          alignCurrentWholeSpread(with: positionAnchor, animated: tapNavigationTransitionDuration > 0)
        }
        processNavigationTarget()
      }

      /// Pans the current whole spread to the edge an explicit navigation
      /// target names, e.g. a step toward its far edge.
      private func alignCurrentWholeSpread(with anchor: ReaderPositionAnchor, animated: Bool) {
        guard let edge = ReaderSpreadEdge(splitPart: anchor.preferredSplitPart),
          let containerView
        else { return }
        containerView.slotViews[deckState.frontSlotIndex].panWholeSpread(to: edge, animated: animated)
      }

      private func wholeSpreadPresentation(for item: ReaderViewItem?) -> WholeSpreadPresentation? {
        guard let item else { return nil }
        return parent.viewModel.wholeSpreadPresentation(
          for: item,
          isDualPagePresentation: parent.mode.isDualPage,
          readingDirection: parent.readingDirection,
          splitWidePageMode: parent.splitWidePageMode,
          relativeTo: deckState.currentItem
        )
      }

      private func cancelDragWithAnimation() {
        transitionToken += 1
        let token = transitionToken
        isAnimatingTransition = true

        if isBlendTransition, transitionDirection != nil {
          animateBlendProgress(to: 0, duration: gestureTransitionDuration, token: token) {
            self.settleDragAndProcessNavigation()
          }
          return
        }

        let cancelTargetOffset: CGFloat = {
          guard transitionDirection == -1,
            let currentItem,
            let pendingTargetItem,
            let currentIndex = parent.viewModel.viewItemIndex(for: currentItem),
            let targetIndex = parent.viewModel.viewItemIndex(for: pendingTargetItem)
          else {
            return 0
          }
          let directionSign = transitionDirectionSign(from: currentIndex, to: targetIndex)
          return backwardStartOffset(for: directionSign)
        }()

        animateDragOffset(to: cancelTargetOffset, duration: gestureTransitionDuration, token: token) {
          self.settleDragAndProcessNavigation()
        }
      }

      private func resetDragStateImmediately() {
        transitionDirection = nil
        dragOffset = 0
        blendProgress = 0
        isAnimatingTransition = false
        UIView.performWithoutAnimation {
          syncSlotContent()
          updateSlotLayout()
        }
        applyPanRecognizerState()
      }

      private func prepareBlendStartIfNeeded() {
        guard blendProgress <= 0 else { return }
        UIView.performWithoutAnimation {
          updateSlotLayout()
          containerView?.layoutIfNeeded()
        }
        CATransaction.flush()
      }

      private func animateBlendProgress(
        to targetProgress: CGFloat,
        duration: Double,
        token: Int,
        completion: @escaping () -> Void
      ) {
        guard containerView != nil else {
          blendProgress = targetProgress
          completion()
          return
        }

        if duration <= 0 || blendProgress == targetProgress {
          blendProgress = targetProgress
          updateSlotLayout()
          guard token == transitionToken else { return }
          completion()
          return
        }

        UIView.animate(
          withDuration: duration,
          delay: 0,
          options: [.curveEaseInOut, .beginFromCurrentState, .allowUserInteraction]
        ) {
          self.blendProgress = targetProgress
          self.updateSlotLayout()
        } completion: { _ in
          guard token == self.transitionToken else { return }
          completion()
        }
      }

      private func animateDragOffset(
        to targetOffset: CGFloat,
        duration: Double,
        token: Int,
        completion: @escaping () -> Void
      ) {
        guard let containerView else {
          dragOffset = targetOffset
          completion()
          return
        }

        if duration <= 0 {
          dragOffset = targetOffset
          updateSlotLayout()
          guard token == transitionToken else { return }
          completion()
          return
        }

        UIView.animate(
          withDuration: duration,
          delay: 0,
          options: [.curveEaseOut, .beginFromCurrentState, .allowUserInteraction]
        ) {
          self.dragOffset = targetOffset
          self.updateSlotLayout()
          containerView.layoutIfNeeded()
        } completion: { _ in
          guard token == self.transitionToken else { return }
          completion()
        }
      }

      private func transitionDuration(for animation: TransitionAnimationKind) -> Double {
        switch animation {
        case .gesture:
          gestureTransitionDuration
        case .tapNavigation:
          tapNavigationTransitionDuration
        }
      }

      private func applyCurrentItem(_ item: ReaderViewItem) {
        let currentAnchor = parent.viewModel.captureCurrentPositionAnchor()
        let focusedPageID = currentAnchor.item == item ? currentAnchor.focusedPageID : item.pageID
        applyCurrentPosition(
          ReaderPositionAnchor(
            item: item,
            focusedPageID: focusedPageID,
            preferredSplitPart: item.preferredSplitPart(preserving: currentAnchor)
          )
        )
      }

      private func applyCurrentPosition(_ anchor: ReaderPositionAnchor) {
        guard let item = anchor.item else { return }
        postTransitionTask?.cancel()
        let token = transitionToken
        parent.viewModel.updateCurrentPosition(anchor: anchor)

        postTransitionTask = Task(priority: .utility) {
          guard !Task.isCancelled else { return }

          let shouldContinue = await MainActor.run { () -> Bool in
            guard token == self.transitionToken else { return false }
            guard self.currentItem == item else { return false }
            return true
          }
          guard shouldContinue else { return }

          await preloadPresentationWindow(around: item)
          await parent.viewModel.preloadPages()
        }
      }

      private func preloadPresentationWindow(around item: ReaderViewItem) async {
        let candidateItems = [
          item,
          parent.viewModel.adjacentViewItem(from: item, offset: 1),
          parent.viewModel.adjacentViewItem(from: item, offset: -1),
        ].compactMap { $0 }

        var pageIDs: [ReaderPageID] = []
        var seenPageIDs: Set<ReaderPageID> = []
        for candidateItem in candidateItems {
          for pageID in candidateItem.pageIDs where seenPageIDs.insert(pageID).inserted {
            pageIDs.append(pageID)
          }
        }

        guard !pageIDs.isEmpty else { return }

        let visiblePageIDs = item.pageIDs
        parent.viewModel.prioritizeVisiblePageLoads(for: visiblePageIDs)

        for pageID in pageIDs {
          guard !Task.isCancelled else { return }
          if visiblePageIDs.contains(pageID) {
            _ = await parent.viewModel.preloadImage(for: pageID)
          } else {
            await parent.viewModel.preloadSpeculativeImage(for: pageID)
          }
        }
      }

      private func syncSlotContent() {
        guard let containerView else { return }
        let viewportSize = containerView.bounds.size
        for (slotIndex, slotView) in containerView.slotViews.enumerated() {
          let renderState = slotRenderState(for: slotIndex)
          let item = deckState.item(at: slotIndex)
          slotView.configure(
            item: item,
            wholeSpread: wholeSpreadPresentation(for: item),
            viewModel: parent.viewModel,
            screenSize: viewportSize,
            readingDirection: parent.readingDirection,
            splitWidePageMode: parent.splitWidePageMode,
            renderConfig: parent.renderConfig,
            readListContext: parent.readListContext,
            isPlaybackActive: renderState.isActive,
            tracksGlobalZoomState: renderState.isActive,
            onDismiss: parent.onDismiss
          )
          slotView.isUserInteractionEnabled = renderState.isVisible && renderState.isActive
        }
      }

      private func updateSlotLayout() {
        guard let containerView else { return }

        for (slotIndex, slotView) in containerView.slotViews.enumerated() {
          let renderState = slotRenderState(for: slotIndex)
          let offset = renderState.isMoving ? dragOffset : 0
          let shadow = pageShadow(for: offset, isElevated: renderState.isElevated)

          slotView.frame = shiftedFrame(for: containerView.bounds, offset: offset)
          slotView.alpha = renderState.alpha
          slotView.isHidden = !renderState.isVisible || slotView.item == nil
          slotView.accessibilityElementsHidden = !renderState.isActive || slotView.isHidden
          slotView.layer.zPosition = CGFloat(renderState.zIndex)
          slotView.layer.masksToBounds = false
          slotView.layer.shadowColor = UIColor.black.cgColor
          slotView.layer.shadowOpacity = Float(shadow.opacity)
          slotView.layer.shadowRadius = shadow.radius
          slotView.layer.shadowOffset = CGSize(width: shadow.x, height: shadow.y)
          slotView.layer.shadowPath = UIBezierPath(rect: slotView.bounds).cgPath
          slotView.isUserInteractionEnabled = renderState.isVisible && renderState.isActive
        }
        updateRefreshMask(in: containerView)
      }

      private var blendTargetSlotIndex: Int? {
        guard let transitionDirection else { return nil }
        return transitionDirection == 1 ? deckState.middleSlotIndex : deckState.backSlotIndex
      }

      private func updateRefreshMask(in containerView: NativeCoverContainerView) {
        let slots = containerView.slotViews
        let targetIndex = isRefreshTransition ? blendTargetSlotIndex : nil
        // Detach first so the mask is never owned by two slots during a hand-off.
        for (slotIndex, slotView) in slots.enumerated()
        where slotIndex != targetIndex && slotView.mask === refreshMaskView {
          slotView.mask = nil
        }
        guard let targetIndex, slots.indices.contains(targetIndex), let transitionDirection else {
          return
        }
        let slotView = slots[targetIndex]
        if slotView.mask !== refreshMaskView {
          UIView.performWithoutAnimation {
            refreshMaskView.update(
              size: slotView.bounds.size,
              edge: refreshEdge(isForward: transitionDirection == 1),
              progress: 0
            )
          }
          slotView.mask = refreshMaskView
        }
        refreshMaskView.update(
          size: slotView.bounds.size,
          edge: refreshEdge(isForward: transitionDirection == 1),
          progress: blendProgress
        )
      }

      /// The sweep enters from the edge the incoming page would slide in from.
      private func refreshEdge(isForward: Bool) -> PageRefreshSweepView.Edge {
        let sign = directionSign(isForward: isForward)
        if parent.mode.isVertical {
          return sign < 0 ? .bottom : .top
        }
        return sign < 0 ? .right : .left
      }

      private func shiftedFrame(for bounds: CGRect, offset: CGFloat) -> CGRect {
        var frame = bounds
        if parent.mode.isVertical {
          frame.origin.y += offset
        } else {
          frame.origin.x += offset
        }
        return frame
      }

      private func slotRenderState(for slotIndex: Int) -> SlotRenderState {
        if isBlendTransition, let targetSlotIndex = blendTargetSlotIndex {
          if slotIndex == targetSlotIndex {
            return SlotRenderState(
              isVisible: true,
              isMoving: false,
              isElevated: false,
              isActive: false,
              zIndex: 2,
              alpha: isRefreshTransition ? 1 : blendProgress
            )
          }
          if slotIndex == deckState.frontSlotIndex {
            return SlotRenderState(
              isVisible: true,
              isMoving: false,
              isElevated: false,
              isActive: true,
              zIndex: 1
            )
          }
          return .hidden
        }

        if let transitionDirection {
          if transitionDirection == 1 {
            if slotIndex == deckState.frontSlotIndex {
              return SlotRenderState(isVisible: true, isMoving: true, isElevated: true, isActive: true, zIndex: 2)
            }
            if slotIndex == deckState.middleSlotIndex {
              return SlotRenderState(
                isVisible: true,
                isMoving: false,
                isElevated: false,
                isActive: false,
                zIndex: 1
              )
            }
            return .hidden
          }

          if slotIndex == deckState.backSlotIndex {
            return SlotRenderState(isVisible: true, isMoving: true, isElevated: true, isActive: false, zIndex: 2)
          }
          if slotIndex == deckState.frontSlotIndex {
            return SlotRenderState(
              isVisible: true,
              isMoving: false,
              isElevated: false,
              isActive: true,
              zIndex: 1
            )
          }
          return .hidden
        }

        // Idle neighbors stay composited underneath the opaque front slot so a
        // page turn reveals an already-rendered page with no fade or first-frame flash.
        if slotIndex == deckState.frontSlotIndex {
          return SlotRenderState(
            isVisible: true,
            isMoving: false,
            isElevated: !isBlendTransition,
            isActive: true,
            zIndex: 2
          )
        }
        if slotIndex == deckState.middleSlotIndex {
          return SlotRenderState(isVisible: true, isMoving: false, isElevated: false, isActive: false, zIndex: 1)
        }
        return SlotRenderState(isVisible: true, isMoving: false, isElevated: false, isActive: false, zIndex: 0)
      }

      private func pageShadow(for offset: CGFloat, isElevated: Bool) -> (
        opacity: Double, radius: CGFloat, x: CGFloat, y: CGFloat
      ) {
        guard !isBlendTransition, isElevated else {
          return (0, 0, 0, 0)
        }

        let isMoving = abs(offset) > TransitionMetrics.cancelThreshold
        let opacity: Double = isMoving ? TransitionMetrics.movingShadowOpacity : TransitionMetrics.idleShadowOpacity
        let radius: CGFloat = isMoving ? TransitionMetrics.movingShadowRadius : TransitionMetrics.idleShadowRadius

        if parent.mode.isVertical {
          let y: CGFloat =
            isMoving
            ? (offset < 0 ? TransitionMetrics.movingShadowOffset : -TransitionMetrics.movingShadowOffset)
            : TransitionMetrics.idleShadowOffset
          return (opacity, radius, 0, y)
        }

        let x: CGFloat =
          isMoving
          ? (offset < 0 ? TransitionMetrics.movingShadowOffset : -TransitionMetrics.movingShadowOffset)
          : 0
        return (opacity, radius, x, TransitionMetrics.idleShadowOffset)
      }

      private func primaryTranslation(from point: CGPoint) -> CGFloat {
        parent.mode.isVertical ? point.y : point.x
      }

      private func secondaryTranslation(from point: CGPoint) -> CGFloat {
        parent.mode.isVertical ? point.x : point.y
      }

      private func primaryVelocity(from point: CGPoint) -> CGFloat {
        parent.mode.isVertical ? point.y : point.x
      }

      private func isPrimaryDirectionalDrag(_ point: CGPoint) -> Bool {
        abs(primaryTranslation(from: point))
          > abs(secondaryTranslation(from: point)) + TransitionMetrics.directionalDragBias
      }

      private func adjacentOffset(for translation: CGFloat) -> Int {
        if parent.mode.isVertical {
          return translation < 0 ? 1 : -1
        }
        if parent.mode.isRTL {
          return translation > 0 ? 1 : -1
        }
        return translation < 0 ? 1 : -1
      }

      private func transitionDirectionSign(from currentIndex: Int, to targetIndex: Int) -> CGFloat {
        directionSign(isForward: targetIndex > currentIndex)
      }

      private func directionSign(isForward: Bool) -> CGFloat {
        if parent.mode.isVertical {
          return isForward ? -1 : 1
        }
        if parent.mode.isRTL {
          return isForward ? 1 : -1
        }
        return isForward ? -1 : 1
      }

      private func backwardStartOffset(for directionSign: CGFloat) -> CGFloat {
        -directionSign * primaryExtent
      }

      private func backwardInteractiveOffset(for translation: CGFloat) -> CGFloat {
        let translationSign: CGFloat = translation >= 0 ? 1 : -1
        let start = backwardStartOffset(for: translationSign)
        let raw = start + translation
        if start < 0 {
          return min(max(raw, start), 0)
        }
        return max(min(raw, start), 0)
      }

      @objc private func handleSingleTap(_ recognizer: ReaderTapGestureRecognizer) {
        guard let input = recognizer.tapInput else { return }
        guard recognizer.state == .ended else { return }
        guard let containerView else { return }
        guard !isTapZoneSuppressed else { return }

        let location = recognizer.location(in: containerView)
        dispatchTapZoneTap(input, at: location, in: containerView)
      }

      @objc private func handleDoubleTap(_: UITapGestureRecognizer) {
        // Page-image zoom recognizers own double-tap; this recognizer only arbitrates tap zones.
      }

      private var isTapZoneSuppressed: Bool {
        // Engaged panel mode is zoomed by definition; that must not suppress stepping.
        (parent.viewModel.isZoomed && !parent.panelModeEngaged)
          || isUserPanning
          || isAnimatingTransition
      }

      private func dispatchTapZoneTap(
        _ input: ReaderNavigationAction, at location: CGPoint, in containerView: NativeCoverContainerView
      ) {
        guard !isTapZoneSuppressed else { return }
        let bounds = containerView.bounds
        guard bounds.width > 0, bounds.height > 0 else { return }
        parent.onTapZoneTap(
          input,
          min(max(location.x / bounds.width, 0), 1),
          min(max(location.y / bounds.height, 0), 1)
        )
      }

      func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
        guard gestureRecognizer === panRecognizer else { return true }
        guard !parent.viewModel.isZoomed else { return false }
        guard !parent.viewModel.isPageContextMenuPresented else { return false }
        guard !isAnimatingTransition else { return false }
        guard let pan = gestureRecognizer as? UIPanGestureRecognizer else { return true }

        let velocity = pan.velocity(in: containerView)
        // A whole spread pans before the page turns: drags it can still follow
        // belong to its scroll view.
        if let containerView,
          let dragX = pan.horizontalDrag(in: containerView),
          containerView.slotViews[deckState.frontSlotIndex].canPanWholeSpread(forHorizontalDrag: dragX)
        {
          return false
        }
        if velocity == .zero {
          return true
        }
        return isPrimaryDirectionalDrag(velocity)
      }

      func gestureRecognizer(
        _ gestureRecognizer: UIGestureRecognizer,
        shouldReceive touch: UITouch
      ) -> Bool {
        touch.view?.hasInteractiveAncestor != true
      }

      func gestureRecognizer(
        _ gestureRecognizer: UIGestureRecognizer,
        shouldRecognizeSimultaneouslyWith otherGestureRecognizer: UIGestureRecognizer
      ) -> Bool {
        false
      }

      func gestureRecognizer(
        _ gestureRecognizer: UIGestureRecognizer,
        shouldRequireFailureOf otherGestureRecognizer: UIGestureRecognizer
      ) -> Bool {
        // A tap that catches a gliding page only stops it.
        if gestureRecognizer === singleTapRecognizer {
          return SpreadPanningScrollView.isPagePan(otherGestureRecognizer)
        }
        guard gestureRecognizer === panRecognizer else { return false }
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
