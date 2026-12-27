#if os(macOS)
  import PDFKit
  import SwiftUI

  struct PdfDocumentView: NSViewRepresentable {
    let documentURL: URL
    let pagePresentation: PdfPagePresentation
    let soloCoverPage: Bool
    let readingDirection: ReadingDirection
    let initialPageNumber: Int
    let targetPageNumber: Int?
    let navigationToken: ReaderNavigationAction
    let onPageChange: (Int, Int, PdfPagePositioning.Origin) -> Void
    let onSingleTap: (CGPoint) -> Void

    func makeCoordinator() -> Coordinator {
      Coordinator(
        onPageChange: onPageChange,
        onSingleTap: onSingleTap
      )
    }

    func makeNSView(context: Context) -> PDFView {
      let pdfView = ReaderPDFView()
      pdfView.coordinator = context.coordinator
      pdfView.autoScales = true
      pdfView.displaysPageBreaks = false
      pdfView.backgroundColor = .clear

      applyPresentationConfiguration(to: pdfView, coordinator: context.coordinator)
      context.coordinator.bind(pdfView: pdfView)
      loadDocument(into: pdfView, coordinator: context.coordinator)
      return pdfView
    }

    func updateNSView(_ pdfView: PDFView, context: Context) {
      context.coordinator.onPageChange = onPageChange
      context.coordinator.onSingleTap = onSingleTap
      context.coordinator.refreshGestureRecognizers(on: pdfView)

      applyPresentationConfiguration(to: pdfView, coordinator: context.coordinator)

      if context.coordinator.loadedDocumentURL != documentURL {
        loadDocument(into: pdfView, coordinator: context.coordinator)
      } else if context.coordinator.lastNavigationToken != navigationToken {
        context.coordinator.lastNavigationToken = navigationToken
        if let targetPageNumber {
          context.coordinator.positioning = .pending(
            page: targetPageNumber, origin: .navigation(navigationToken))
          context.coordinator.position(in: pdfView)
        }
      }
    }

    private func applyPresentationConfiguration(to pdfView: PDFView, coordinator: Coordinator) {
      let direction: ReadingDirection = readingDirection == .webtoon ? .vertical : readingDirection

      if coordinator.lastResolvedPagePresentation == pagePresentation,
        coordinator.lastResolvedReadingDirection == direction,
        coordinator.lastResolvedSoloCoverPage == soloCoverPage
      {
        return
      }

      if pdfView.document != nil {
        coordinator.positioning = .pending(
          page: PdfPagePositioning.displayedPage(in: pdfView) ?? initialPageNumber, origin: .presentation)
      }
      let displayMode: PDFDisplayMode

      switch pagePresentation {
      case .auto:
        displayMode = .singlePage
      case .singlePaged:
        displayMode = .singlePage
      case .singleContinuous:
        displayMode = .singlePageContinuous
      case .dualContinuous:
        displayMode = .twoUpContinuous
      }

      pdfView.displayMode = displayMode
      pdfView.displayDirection = direction == .vertical ? .vertical : .horizontal
      pdfView.displaysRTL = direction == .rtl
      pdfView.displaysAsBook = pagePresentation == .dualContinuous && soloCoverPage

      coordinator.lastResolvedPagePresentation = pagePresentation
      coordinator.lastResolvedReadingDirection = direction
      coordinator.lastResolvedSoloCoverPage = soloCoverPage

      coordinator.position(in: pdfView)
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
      var positioning = PdfPagePositioning.idle
      private weak var singleClickRecognizer: NSClickGestureRecognizer?
      private weak var doubleClickRecognizer: NSClickGestureRecognizer?
      private weak var longPressRecognizer: NSPressGestureRecognizer?
      private var singleClickWorkItem: DispatchWorkItem?
      private var lastDoubleClickTime: Date = .distantPast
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

      func refreshGestureRecognizers(on pdfView: PDFView) {
        attachRecognizers(to: pdfView)
      }

      private func attachRecognizers(to pdfView: PDFView) {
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

        let recognizer = NSClickGestureRecognizer(target: self, action: #selector(handleSingleClick(_:)))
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
        scrollOrigin = .navigation(observedPDFView.currentWheelAction ?? ReaderNavigationAction())
      }

      @objc private func scrollEnded(_ notification: Notification) {
        guard let scroll = notification.object as? NSScrollView, scroll === activeScrollView else { return }
        activeScrollView = nil
        scrollOrigin = .presentation
      }

      @objc
      private func handlePageChanged() {
        guard let observedPDFView else { return }
        let origin = observedPDFView.currentWheelAction.map(PdfPagePositioning.Origin.navigation) ?? scrollOrigin
        notifyPositionedPage(from: observedPDFView, origin: origin)
      }

      @objc
      private func handleDoubleClick(_ recognizer: NSClickGestureRecognizer) {
        guard recognizer.state == .ended else { return }
        singleClickWorkItem?.cancel()
        lastDoubleClickTime = Date()
      }

      @objc
      private func handleLongPress(_: NSPressGestureRecognizer) {}

      @objc
      private func handleSingleClick(_ recognizer: NSClickGestureRecognizer) {
        singleClickWorkItem?.cancel()
        if Date().timeIntervalSince(lastDoubleClickTime) < 0.35 { return }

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

        let item = DispatchWorkItem { [weak self] in
          self?.onSingleTap(normalizedPoint)
        }
        singleClickWorkItem = item
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3, execute: item)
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

      func gestureRecognizerShouldBegin(_ gestureRecognizer: NSGestureRecognizer) -> Bool {
        if gestureRecognizer === singleClickRecognizer || gestureRecognizer === doubleClickRecognizer {
          hadSelectionAtClickStart = (observedPDFView?.currentSelection != nil)
        }
        return true
      }
    }
  }
#endif
