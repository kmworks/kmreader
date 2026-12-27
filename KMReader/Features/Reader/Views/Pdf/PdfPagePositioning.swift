#if os(iOS) || os(macOS)
  import PDFKit

  @MainActor
  enum PdfPagePositioning {
    case displaying(anchor: Int?)
    case pending(page: Int, origin: Origin)
    case applying

    enum Origin {
      case presentation
      case navigation(ReaderNavigationAction)
    }

    static func isNavigation(_ action: PDFAction) -> Bool {
      if action is PDFActionGoTo { return true }
      guard let named = action as? PDFActionNamed else { return false }
      switch named.name {
      case .nextPage, .previousPage, .firstPage, .lastPage, .goBack, .goForward, .goToPage:
        return true
      case .none, .find, .print, .zoomIn, .zoomOut:
        return false
      @unknown default:
        return false
      }
    }

    static func isVisible(_ page: Int, in view: PDFView) -> Bool {
      guard let document = view.document, page > 0, page <= document.pageCount,
        let target = document.page(at: page - 1)
      else { return false }
      return view.currentPage === target || view.visiblePages.contains { $0 === target }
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

  extension PdfDocumentView.Coordinator {
    func position(in view: PDFView) {
      guard case .pending(let target, let origin) = positioning, !view.bounds.isEmpty, view.document != nil else {
        return
      }
      positioning = .applying
      PdfPagePositioning.apply(page: target, to: view)
      land(in: view, target: target, origin: origin)
    }

    func land(in view: PDFView, target: Int?, origin: PdfPagePositioning.Origin) {
      let anchor = target.flatMap { PdfPagePositioning.isVisible($0, in: view) ? $0 : nil }
      positioning = .displaying(anchor: anchor)
      guard let page = anchor ?? PdfPagePositioning.displayedPage(in: view), let document = view.document else {
        return
      }
      onPageChange(page, document.pageCount, target == anchor ? origin : .presentation)
    }

    func notifyPositionedPage(from view: PDFView, origin: PdfPagePositioning.Origin) {
      guard case .displaying(let anchor) = positioning else { return }
      // PDFKit can change its preferred page within a spread during layout.
      // Keep the selected page until native navigation or loss of visibility.
      if case .presentation = origin, let anchor, PdfPagePositioning.isVisible(anchor, in: view) { return }
      land(in: view, target: nil, origin: origin)
    }
  }
#endif
