#if os(iOS) || os(macOS)
  import PDFKit

  /// A document load, configuration change or jump owns its PDFKit corrections.
  /// Replacing the move also revokes all of its outstanding layout callbacks.
  @MainActor
  final class PdfPagePositioning {
    enum Origin { case presentation, navigation }

    let page: Int
    let origin: Origin

    init(page: Int, origin: Origin) {
      self.page = page
      self.origin = origin
    }

    static func displayedPage(in view: PDFView) -> Int? {
      guard let document = view.document, let current = view.currentPage else { return nil }
      let index = document.index(for: current)
      guard (0..<document.pageCount).contains(index) else { return nil }
      return index + 1
    }

    func apply(to view: PDFView) {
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
        coordinator.positioning = nil
        return
      }
      let page = max(1, min(initialPageNumber, max(1, document.pageCount)))
      coordinator.positioning = PdfPagePositioning(page: page, origin: .presentation)
      pdfView.document = document
      coordinator.loadedDocumentURL = documentURL
      coordinator.lastNavigationToken = navigationToken
      coordinator.position(in: pdfView)
    }
  }

  extension PdfDocumentView.Coordinator {
    func position(in view: PDFView) {
      guard let move = positioning, view.document != nil else { return }
      move.apply(to: view)
      notifyPositionedPage(from: view)

      // PDFKit can reset the displayed page repeatedly during initial layout.
      let retryDelays: [TimeInterval] = [0.0, 0.05, 0.2, 0.5, 1.0]
      for (index, delay) in retryDelays.enumerated() {
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self, weak view] in
          guard let self, let view, positioning === move else { return }
          if PdfPagePositioning.displayedPage(in: view) != move.page {
            move.apply(to: view)
          }
          if index == retryDelays.indices.last, positioning === move {
            positioning = nil
            notifyPositionedPage(from: view, settled: move)
          }
        }
      }
    }

    func notifyPositionedPage(from view: PDFView, settled: PdfPagePositioning? = nil) {
      guard let page = PdfPagePositioning.displayedPage(in: view), let document = view.document else { return }
      if let positioning, page != positioning.page { return }
      let move = settled ?? positioning
      let origin: PdfPagePositioning.Origin
      if let move {
        origin = page == move.page ? move.origin : .presentation
      } else {
        origin = .navigation
      }
      onPageChange(page, document.pageCount, origin)
    }
  }
#endif
