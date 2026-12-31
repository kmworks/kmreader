#if os(iOS) || os(macOS)
  import PDFKit
  import SwiftUI

  @MainActor
  struct PdfDocumentView {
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

    func makeView(coordinator: Coordinator) -> PDFView {
      let pdfView = ReaderPDFView()
      pdfView.coordinator = coordinator
      pdfView.autoScales = true
      pdfView.displaysPageBreaks = false
      pdfView.backgroundColor = .clear
      coordinator.bind(pdfView: pdfView)
      updateView(pdfView, coordinator: coordinator)
      return pdfView
    }

    func updateView(_ pdfView: PDFView, coordinator: Coordinator) {
      coordinator.onPageChange = onPageChange
      coordinator.onSingleTap = onSingleTap

      let direction: ReadingDirection = readingDirection == .webtoon ? .vertical : readingDirection
      let reconfigure =
        coordinator.lastResolvedPagePresentation != pagePresentation
        || coordinator.lastResolvedReadingDirection != direction
        || coordinator.lastResolvedSoloCoverPage != soloCoverPage
      let load = coordinator.loadedDocumentURL != documentURL
      let navigate = coordinator.lastNavigationToken != navigationToken
      guard load || reconfigure || navigate else { return }

      // Resolve one destination before PDFKit can report intermediate pages
      // while replacing its document or rebuilding its scroll views.
      var destination = coordinator.positioning
      if load {
        destination = .pending(page: initialPageNumber, origin: .presentation)
      } else if navigate, let targetPageNumber {
        destination = .pending(page: targetPageNumber, origin: .navigation(navigationToken))
      } else if reconfigure, case .displaying(let anchor) = destination {
        let page =
          PdfPagePositioning.visiblePageNumber(anchor, in: pdfView)
          ?? PdfPagePositioning.displayedPage(in: pdfView) ?? initialPageNumber
        destination = .pending(page: page, origin: .presentation)
      }

      coordinator.positioning = .applying
      coordinator.clearScrollTracking()
      coordinator.lastNavigationToken = navigationToken
      if reconfigure {
        configure(pdfView, direction: direction)
        coordinator.lastResolvedPagePresentation = pagePresentation
        coordinator.lastResolvedReadingDirection = direction
        coordinator.lastResolvedSoloCoverPage = soloCoverPage
      }
      if load {
        pdfView.document = nil
      }
      let document = load ? ReaderPDFDocument(url: documentURL) : pdfView.readerDocument
      let reversed = pagePresentation == .singleContinuous && direction == .rtl
      if let document, document.isReversed != reversed {
        pdfView.document = nil
        document.setReversed(reversed)
      }
      if pdfView.document !== document {
        pdfView.document = document
      }
      if load {
        coordinator.loadedDocumentURL = document == nil ? nil : documentURL
      }
      if load || reconfigure {
        coordinator.attachRecognizers(to: pdfView)
        #if os(iOS)
          configureScrolling(in: pdfView, coordinator: coordinator)
        #endif
      }
      coordinator.positioning = destination
      coordinator.position(in: pdfView)
    }

    private func configure(_ pdfView: PDFView, direction: ReadingDirection) {
      let displayMode: PDFDisplayMode
      switch pagePresentation {
      case .auto, .singlePaged:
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
      #if os(iOS)
        pdfView.usePageViewController(pagePresentation == .singlePaged, withViewOptions: nil)
      #endif
    }
  }
#endif
