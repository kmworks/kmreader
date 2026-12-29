#if os(iOS)
  import PDFKit
  import SwiftUI

  extension PdfDocumentView: UIViewRepresentable {
    func makeUIView(context: Context) -> PDFView {
      makeView(coordinator: context.coordinator)
    }

    func updateUIView(_ pdfView: PDFView, context: Context) {
      updateView(pdfView, coordinator: context.coordinator)
    }

    // PDFView's internal scroll views use .automatic inset adjustment, so a
    // status bar / safe area change (controls overlay toggles it) shifts the
    // rendered page vertically on iOS 18. Lock all of them to .never.
    func configureScrolling(in view: UIView, coordinator: Coordinator) {
      coordinator.resetScrollObservation()
      configureScrollingRecursively(in: view, coordinator: coordinator)
    }

    private func configureScrollingRecursively(in view: UIView, coordinator: Coordinator) {
      if let scrollView = view as? UIScrollView {
        scrollView.contentInsetAdjustmentBehavior = .never
        scrollView.panGestureRecognizer.addTarget(coordinator, action: #selector(Coordinator.scrollPan(_:)))
      }
      for subview in view.subviews {
        configureScrollingRecursively(in: subview, coordinator: coordinator)
      }
    }

    final class Coordinator: NSObject, UIGestureRecognizerDelegate {
      var onPageChange: (Int, Int, PdfPagePositioning.Origin) -> Void
      var onSingleTap: (CGPoint) -> Void
      var loadedDocumentURL: URL?
      var lastNavigationToken: ReaderNavigationAction?
      var lastResolvedPagePresentation: PdfPagePresentation?
      var lastResolvedReadingDirection: ReadingDirection?
      var lastResolvedSoloCoverPage: Bool?
      private weak var observedPDFView: ReaderPDFView?
      private weak var activeScrollView: UIScrollView?
      private var scrollObservation: NSKeyValueObservation?
      private var scrollOrigin = PdfPagePositioning.Origin.presentation
      var positioning = PdfPagePositioning.displaying(anchor: nil)
      // PDFKit's own current page when the position was last reported.
      weak var reportedNativePage: PDFPage?
      var anchorSpread: Range<Int>?
      var activeScroll: PdfPagePositioning.ActiveScroll?
      var pendingScroll: PdfPagePositioning.PendingScroll?
      var lastScrollExtent: PdfPagePositioning.ScrollExtent?
      private weak var singleTapRecognizer: UITapGestureRecognizer?
      private weak var doubleTapRecognizer: UITapGestureRecognizer?
      private weak var longPressRecognizer: UILongPressGestureRecognizer?
      private var hadSelectionAtTouchStart = false
      private var singleTapStartPoint: CGPoint?
      private var singleTapStartTime: TimeInterval = 0

      // Stricter than UITapGestureRecognizer's built-in slop: slow/short drags
      // must not toggle the reader overlays. The duration budget includes
      // the wait for the double-tap/long-press failure requirements, so it must
      // stay comfortably above a quick tap's handler delivery latency.
      private let singleTapMaximumMovement: CGFloat = 10
      private let singleTapMaximumDuration: TimeInterval = 0.75

      init(
        onPageChange: @escaping (Int, Int, PdfPagePositioning.Origin) -> Void,
        onSingleTap: @escaping (CGPoint) -> Void
      ) {
        self.onPageChange = onPageChange
        self.onSingleTap = onSingleTap
        super.init()
      }

      deinit {
        NotificationCenter.default.removeObserver(self)
      }

      func bind(pdfView: ReaderPDFView) {
        if let observedPDFView {
          NotificationCenter.default.removeObserver(
            self,
            name: .PDFViewPageChanged,
            object: observedPDFView
          )
        }

        observedPDFView = pdfView
        attachRecognizers(to: pdfView)
        NotificationCenter.default.addObserver(
          self,
          selector: #selector(handlePageChanged),
          name: .PDFViewPageChanged,
          object: pdfView
        )
      }

      func attachRecognizers(to pdfView: PDFView) {
        if let existingDoubleTapRecognizer = doubleTapRecognizer {
          if existingDoubleTapRecognizer.view !== pdfView {
            existingDoubleTapRecognizer.view?.removeGestureRecognizer(existingDoubleTapRecognizer)
            pdfView.addGestureRecognizer(existingDoubleTapRecognizer)
          }
        } else {
          let recognizer = UITapGestureRecognizer(target: self, action: #selector(handleDoubleTap(_:)))
          recognizer.numberOfTapsRequired = 2
          recognizer.cancelsTouchesInView = false
          recognizer.delegate = self
          pdfView.addGestureRecognizer(recognizer)
          doubleTapRecognizer = recognizer
        }

        if let existingLongPressRecognizer = longPressRecognizer {
          if existingLongPressRecognizer.view !== pdfView {
            existingLongPressRecognizer.view?.removeGestureRecognizer(existingLongPressRecognizer)
            pdfView.addGestureRecognizer(existingLongPressRecognizer)
          }
        } else {
          let recognizer = UILongPressGestureRecognizer(target: self, action: #selector(handleLongPress(_:)))
          recognizer.delegate = self
          pdfView.addGestureRecognizer(recognizer)
          longPressRecognizer = recognizer
        }

        if let singleTapRecognizer {
          if singleTapRecognizer.view !== pdfView {
            singleTapRecognizer.view?.removeGestureRecognizer(singleTapRecognizer)
            pdfView.addGestureRecognizer(singleTapRecognizer)
          }
          return
        }

        let recognizer = UITapGestureRecognizer(target: self, action: #selector(handleSingleTap(_:)))
        recognizer.numberOfTapsRequired = 1
        recognizer.cancelsTouchesInView = false
        recognizer.delegate = self
        if let doubleTapRecognizer {
          recognizer.require(toFail: doubleTapRecognizer)
        }
        if let longPressRecognizer {
          recognizer.require(toFail: longPressRecognizer)
        }
        pdfView.addGestureRecognizer(recognizer)
        singleTapRecognizer = recognizer
      }

      func resetScrollObservation() {
        scrollObservation = nil
        activeScrollView = nil
        scrollOrigin = .presentation
        clearScrollTracking()
      }

      @objc func scrollPan(_ gesture: UIPanGestureRecognizer) {
        guard gesture.state == .began else { return }
        activeScrollView = gesture.view as? UIScrollView
        scrollOrigin = observedPDFView?.beginDrag() ?? .presentation
        if let observedPDFView, let activeScrollView {
          beginUserScroll(
            origin: scrollOrigin,
            start: PdfPagePositioning.scrollExtent(in: observedPDFView, scrollView: activeScrollView)
          )
        }
        scrollObservation = activeScrollView?.observe(\.contentOffset) { [weak self] _, _ in
          MainActor.assumeIsolated { self?.scrollMoved() }
        }
      }

      private var currentScrollOrigin: PdfPagePositioning.Origin {
        let scrolling = activeScrollView.map { $0.isDragging || $0.isDecelerating } ?? false
        return scrolling ? scrollOrigin : .presentation
      }

      private func scrollMoved() {
        guard let observedPDFView, let activeScrollView else { return }
        handleScroll(
          in: observedPDFView,
          extent: PdfPagePositioning.scrollExtent(in: observedPDFView, scrollView: activeScrollView),
          viewport: activeScrollView.bounds,
          origin: currentScrollOrigin)
      }

      @objc
      private func handlePageChanged() {
        guard let observedPDFView else { return }
        handleNativePageChange(
          in: observedPDFView,
          extent: activeScrollView.flatMap { PdfPagePositioning.scrollExtent(in: observedPDFView, scrollView: $0) },
          viewport: activeScrollView?.bounds,
          origin: currentScrollOrigin)
      }

      @objc
      private func handleDoubleTap(_: UITapGestureRecognizer) {}

      @objc
      private func handleLongPress(_: UILongPressGestureRecognizer) {}

      @objc
      private func handleSingleTap(_ recognizer: UITapGestureRecognizer) {
        guard let pdfView = recognizer.view as? PDFView else { return }
        if hadSelectionAtTouchStart || pdfView.currentSelection != nil {
          hadSelectionAtTouchStart = false
          return
        }

        if let startPoint = singleTapStartPoint {
          let endPoint = recognizer.location(in: pdfView)
          let movement = hypot(endPoint.x - startPoint.x, endPoint.y - startPoint.y)
          let duration = ProcessInfo.processInfo.systemUptime - singleTapStartTime
          singleTapStartPoint = nil
          guard movement <= singleTapMaximumMovement, duration <= singleTapMaximumDuration else { return }
        }

        let size = pdfView.bounds.size
        guard size.width > 0, size.height > 0 else { return }

        let location = recognizer.location(in: pdfView)
        let normalizedPoint = CGPoint(
          x: max(0, min(1, location.x / size.width)),
          y: max(0, min(1, location.y / size.height))
        )

        onSingleTap(normalizedPoint)
      }

      func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
        hadSelectionAtTouchStart = (observedPDFView?.currentSelection != nil)
        // Record the start point in the PDFView's coordinate space, matching
        // the end point measured in handleSingleTap. touch.view is a private
        // subview with its own origin/scroll offset, so mixing the two spaces
        // inflates the movement and rejects every tap.
        if gestureRecognizer === singleTapRecognizer, let pdfView = observedPDFView {
          pdfView.beginPointer(ReaderNavigationAction(), at: touch.location(in: pdfView))
          singleTapStartPoint = touch.location(in: pdfView)
          singleTapStartTime = touch.timestamp
        }
        return !isInteractiveElement(touch.view)
      }

      func gestureRecognizer(
        _ gestureRecognizer: UIGestureRecognizer,
        shouldRecognizeSimultaneouslyWith otherGestureRecognizer: UIGestureRecognizer
      ) -> Bool {
        true
      }

      private func isInteractiveElement(_ view: UIView?) -> Bool {
        var current = view
        while let candidate = current {
          if candidate is UIControl {
            return true
          }

          let className = NSStringFromClass(type(of: candidate))
          if className.contains("Button")
            || className.contains("Slider")
            || className.contains("Switch")
            || className.contains("TextField")
            || className.contains("TextView")
            || className.contains("Segmented")
            || className.contains("NavigationBar")
            || className.contains("Toolbar")
            || className.contains("Menu")
            || className.contains("ContextMenu")
            || className.contains("Popover")
          {
            return true
          }

          if candidate.isAccessibilityElement {
            let traits = candidate.accessibilityTraits
            if traits.contains(.button) || traits.contains(.link) {
              return true
            }
          }

          current = candidate.superview
        }

        return false
      }
    }
  }
#endif
