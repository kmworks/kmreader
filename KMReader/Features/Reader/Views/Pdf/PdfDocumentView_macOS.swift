#if os(macOS)
  import PDFKit
  import SwiftUI

  extension PdfDocumentView: NSViewRepresentable {
    func makeNSView(context: Context) -> PDFView {
      makeView(coordinator: context.coordinator)
    }

    func updateNSView(_ pdfView: PDFView, context: Context) {
      updateView(pdfView, coordinator: context.coordinator)
    }

    final class Coordinator: NSObject, NSGestureRecognizerDelegate {
      var onPageChange: (Int, Int, PdfPagePositioning.Origin) -> Void
      var onSingleTap: (CGPoint) -> Void
      var loadedDocumentURL: URL?
      var lastNavigationToken: ReaderNavigationAction?
      var lastResolvedPagePresentation: PdfPagePresentation?
      var lastResolvedReadingDirection: ReadingDirection?
      var lastResolvedSoloCoverPage: Bool?
      private weak var observedPDFView: ReaderPDFView?
      private weak var activeScrollView: NSScrollView?
      private var scrollOrigin = PdfPagePositioning.Origin.presentation
      var positioning = PdfPagePositioning.displaying(anchor: nil)
      // PDFKit's own current page when the position was last reported.
      weak var reportedNativePage: PDFPage?
      var anchorSpread: Range<Int>?
      var activeScroll: PdfPagePositioning.ActiveScroll?
      var pendingScroll: PdfPagePositioning.PendingScroll?
      var lastScrollExtent: PdfPagePositioning.ScrollExtent?
      private weak var scrolledClipView: NSClipView?
      private weak var singleClickRecognizer: NSClickGestureRecognizer?
      private weak var doubleClickRecognizer: NSClickGestureRecognizer?
      private weak var longPressRecognizer: NSPressGestureRecognizer?
      private var hadSelectionAtClickStart = false

      init(
        onPageChange: @escaping (Int, Int, PdfPagePositioning.Origin) -> Void,
        onSingleTap: @escaping (CGPoint) -> Void
      ) {
        self.onPageChange = onPageChange
        self.onSingleTap = onSingleTap
        super.init()
        NotificationCenter.default.addObserver(
          self, selector: #selector(scrollBegan(_:)), name: NSScrollView.willStartLiveScrollNotification, object: nil)
        NotificationCenter.default.addObserver(
          self, selector: #selector(scrollEnded(_:)), name: NSScrollView.didEndLiveScrollNotification, object: nil)
        NotificationCenter.default.addObserver(
          self, selector: #selector(boundsChanged(_:)), name: NSView.boundsDidChangeNotification, object: nil)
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
        if let existingDoubleClickRecognizer = doubleClickRecognizer {
          if existingDoubleClickRecognizer.view !== pdfView {
            existingDoubleClickRecognizer.view?.removeGestureRecognizer(existingDoubleClickRecognizer)
            pdfView.addGestureRecognizer(existingDoubleClickRecognizer)
          }
        } else {
          let recognizer = NSClickGestureRecognizer(target: self, action: #selector(handleDoubleClick(_:)))
          recognizer.numberOfClicksRequired = 2
          recognizer.delegate = self
          pdfView.addGestureRecognizer(recognizer)
          doubleClickRecognizer = recognizer
        }

        if let existingLongPressRecognizer = longPressRecognizer {
          if existingLongPressRecognizer.view !== pdfView {
            existingLongPressRecognizer.view?.removeGestureRecognizer(existingLongPressRecognizer)
            pdfView.addGestureRecognizer(existingLongPressRecognizer)
          }
        } else {
          let recognizer = NSPressGestureRecognizer(target: self, action: #selector(handleLongPress(_:)))
          recognizer.delegate = self
          pdfView.addGestureRecognizer(recognizer)
          longPressRecognizer = recognizer
        }

        if let singleClickRecognizer {
          if singleClickRecognizer.view !== pdfView {
            singleClickRecognizer.view?.removeGestureRecognizer(singleClickRecognizer)
            pdfView.addGestureRecognizer(singleClickRecognizer)
          }
          return
        }

        let recognizer = ReaderClickGestureRecognizer(target: self, action: #selector(handleSingleClick(_:)))
        recognizer.onPress = { [weak self] input, event in
          guard let self, let observedPDFView else { return }
          hadSelectionAtClickStart = observedPDFView.currentSelection != nil
          observedPDFView.beginPointer(input, at: observedPDFView.convert(event.locationInWindow, from: nil))
        }
        recognizer.numberOfClicksRequired = 1
        recognizer.delegate = self
        pdfView.addGestureRecognizer(recognizer)
        singleClickRecognizer = recognizer
      }

      @objc private func scrollBegan(_ notification: Notification) {
        guard let observedPDFView, let scroll = notification.object as? NSScrollView,
          scroll.isDescendant(of: observedPDFView)
        else { return }
        activeScrollView = scroll
        scrollOrigin =
          observedPDFView.currentEventAction.map(PdfPagePositioning.Origin.navigation) ?? observedPDFView.beginDrag()
        beginUserScroll(
          origin: scrollOrigin,
          start: PdfPagePositioning.scrollExtent(in: observedPDFView, clipView: scroll.contentView)
        )
      }

      @objc private func scrollEnded(_ notification: Notification) {
        guard let scroll = notification.object as? NSScrollView, scroll === activeScrollView else { return }
        activeScrollView = nil
        scrollOrigin = .presentation
        endUserScroll()
      }

      private func currentScrollOrigin(in view: ReaderPDFView) -> PdfPagePositioning.Origin {
        view.currentEventAction.map(PdfPagePositioning.Origin.navigation) ?? scrollOrigin
      }

      @objc private func boundsChanged(_ notification: Notification) {
        guard let observedPDFView, let clip = notification.object as? NSClipView,
          clip.isDescendant(of: observedPDFView)
        else { return }
        scrolledClipView = clip
        handleScroll(
          in: observedPDFView,
          extent: PdfPagePositioning.scrollExtent(in: observedPDFView, clipView: clip),
          viewport: clip.bounds,
          origin: currentScrollOrigin(in: observedPDFView))
      }

      @objc
      private func handlePageChanged() {
        guard let observedPDFView else { return }
        handleNativePageChange(
          in: observedPDFView,
          extent: scrolledClipView.flatMap { PdfPagePositioning.scrollExtent(in: observedPDFView, clipView: $0) },
          viewport: scrolledClipView?.bounds,
          origin: currentScrollOrigin(in: observedPDFView))
      }

      @objc
      private func handleDoubleClick(_: NSClickGestureRecognizer) {}

      @objc
      private func handleLongPress(_: NSPressGestureRecognizer) {}

      @objc
      private func handleSingleClick(_ recognizer: NSClickGestureRecognizer) {
        guard let pdfView = recognizer.view as? PDFView else { return }
        if hadSelectionAtClickStart || pdfView.currentSelection != nil {
          hadSelectionAtClickStart = false
          return
        }

        let size = pdfView.bounds.size
        guard size.width > 0, size.height > 0 else { return }

        let location = recognizer.location(in: pdfView)
        let normalizedPoint = CGPoint(
          x: max(0, min(1, location.x / size.width)),
          y: max(0, min(1, 1.0 - (location.y / size.height)))
        )

        onSingleTap(normalizedPoint)
      }

      func gestureRecognizer(
        _ gestureRecognizer: NSGestureRecognizer,
        shouldRecognizeSimultaneouslyWith otherGestureRecognizer: NSGestureRecognizer
      ) -> Bool {
        true
      }

      func gestureRecognizer(
        _ gestureRecognizer: NSGestureRecognizer,
        shouldRequireFailureOf otherGestureRecognizer: NSGestureRecognizer
      ) -> Bool {
        gestureRecognizer === singleClickRecognizer && otherGestureRecognizer === longPressRecognizer
      }
    }
  }
#endif
