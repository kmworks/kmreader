#if os(iOS) || os(macOS)
  import PDFKit

  @MainActor
  enum PdfPagePositioning {
    case idle
    case pending(page: Int, origin: Origin)
    case applying

    enum Origin {
      case presentation
      case navigation(ReaderNavigationAction)
    }

    static func displayedPage(in view: PDFView) -> Int? {
      guard let document = view.document, let current = view.currentPage else { return nil }
      let index = document.index(for: current)
      guard (0..<document.pageCount).contains(index) else { return nil }
      return index + 1
    }

    static func apply(page: Int, to view: PDFView) {
      guard let document = view.document, document.pageCount > 0,
        let target = document.page(at: min(max(0, page - 1), document.pageCount - 1))
      else { return }
      let bounds = target.bounds(for: view.displayBox)
      let destination = PDFDestination(page: target, at: CGPoint(x: bounds.minX, y: bounds.maxY))
      destination.zoom = kPDFDestinationUnspecifiedValue
      view.go(to: destination)
    }
  }

  extension PdfDocumentView {
    func loadDocument(into pdfView: PDFView, coordinator: Coordinator) {
      guard let document = PDFDocument(url: documentURL) else {
        coordinator.positioning = .idle
        return
      }
      let page = max(1, min(initialPageNumber, max(1, document.pageCount)))
      coordinator.positioning = .pending(page: page, origin: .presentation)
      pdfView.document = document
      coordinator.loadedDocumentURL = documentURL
      coordinator.lastNavigationToken = navigationToken
      coordinator.position(in: pdfView)
    }
  }

  extension PdfDocumentView.Coordinator {
    func position(in view: PDFView) {
      guard case .pending(let target, let origin) = positioning, !view.bounds.isEmpty, view.document != nil else {
        return
      }
      positioning = .applying
      PdfPagePositioning.apply(page: target, to: view)
      positioning = .idle
      notifyPositionedPage(from: view, target: target, origin: origin)
    }

    func notifyPositionedPage(
      from view: PDFView, target: Int? = nil, origin: PdfPagePositioning.Origin = .navigation(ReaderNavigationAction())
    ) {
      guard case .idle = positioning, let page = PdfPagePositioning.displayedPage(in: view),
        let document = view.document
      else { return }
      let origin: PdfPagePositioning.Origin = target == nil || target == page ? origin : .presentation
      onPageChange(page, document.pageCount, origin)
    }
  }
#endif
