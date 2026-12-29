#if os(iOS) || os(macOS)
  import PDFKit

  @MainActor
  enum PdfPagePositioning {
    case displaying(anchor: PDFPage?)
    case pending(page: Int, origin: Origin)
    case applying

    enum Origin {
      case presentation
      case navigation(ReaderNavigationAction)
    }

    /// Where a user scroll has left the viewport. PDFKit may announce the page
    /// there only after the scroll has ended.
    struct UserScroll {
      let viewport: CGRect
      let origin: Origin
    }

    enum Command {
      case destination(PDFPage)
      case named(from: PDFPage, frame: CGRect?)
      case presentation

      init(_ action: PDFAction, in view: PDFView) {
        if let page = (action as? PDFActionGoTo)?.destination.page {
          self = .destination(page)
          return
        }
        guard let named = action as? PDFActionNamed, let page = view.currentPage else {
          self = .presentation
          return
        }
        switch named.name {
        case .nextPage, .previousPage, .firstPage, .lastPage, .goBack, .goForward, .goToPage:
          self = .named(from: page, frame: PdfPagePositioning.continuousFrame(of: page, in: view))
        case .none, .find, .print, .zoomIn, .zoomOut:
          self = .presentation
        @unknown default:
          self = .presentation
        }
      }
    }

    static func continuousFrame(of page: PDFPage, in view: PDFView) -> CGRect? {
      switch view.displayMode {
      case .singlePageContinuous, .twoUpContinuous:
        return view.convert(page.bounds(for: view.displayBox), from: page)
      default:
        return nil
      }
    }

    // In continuous mode PDFKit can select a page without moving the viewport.
    // Its visiblePages list can also be empty during a successful jump.
    static func visiblePageNumber(_ page: PDFPage?, in view: PDFView) -> Int? {
      guard let document = view.document, let page, page.document === document else { return nil }
      let index = document.index(for: page)
      guard (0..<document.pageCount).contains(index) else { return nil }
      if let frame = continuousFrame(of: page, in: view) {
        guard !frame.intersection(view.bounds).isEmpty else { return nil }
      } else {
        guard view.currentPage === page || view.visiblePages.contains(where: { $0 === page }) else { return nil }
      }
      return index + 1
    }

    static func displayedPage(in view: PDFView) -> Int? {
      visiblePageNumber(view.currentPage, in: view)
    }

    // PDFKit reports the page in the middle of the viewport, which need not be
    // the last one when a continuous document is scrolled to its end.
    static func pageAtDocumentEnd(in view: PDFView) -> PDFPage? {
      guard let document = view.document, let first = document.page(at: 0),
        let last = document.page(at: document.pageCount - 1),
        let firstFrame = continuousFrame(of: first, in: view),
        let frame = continuousFrame(of: last, in: view), frame.intersects(view.bounds)
      else { return nil }
      let remaining: CGFloat
      if view.displayDirection == .horizontal {
        // displaysRTL does not guarantee a mirrored page order.
        remaining =
          frame.midX < firstFrame.midX ? view.bounds.minX - frame.minX : frame.maxX - view.bounds.maxX
      } else {
        #if os(macOS)
          remaining = view.isFlipped ? frame.maxY - view.bounds.maxY : view.bounds.minY - frame.minY
        #else
          remaining = frame.maxY - view.bounds.maxY
        #endif
      }
      return remaining <= 1 ? last : nil
    }

    static func apply(page: Int, to view: PDFView) -> PDFPage? {
      guard let document = view.document, document.pageCount > 0,
        let target = document.page(at: min(max(0, page - 1), document.pageCount - 1))
      else { return nil }
      let bounds = target.bounds(for: view.displayBox)
      let destination = PDFDestination(page: target, at: CGPoint(x: bounds.minX, y: bounds.maxY))
      destination.zoom = kPDFDestinationUnspecifiedValue
      view.go(to: destination)
      return target
    }
  }

  extension PdfDocumentView.Coordinator {
    func position(in view: PDFView) {
      guard case .pending(let target, let origin) = positioning, !view.bounds.isEmpty, view.document != nil else {
        return
      }
      positioning = .applying
      userScroll = nil
      let page = PdfPagePositioning.apply(page: target, to: view)
      positioning = .displaying(anchor: nil)
      land(in: view, target: page, origin: origin)
    }

    // PDFKit may send intermediate page changes while performing an action.
    // A named command has no destination until PDFKit actually changes pages.
    func perform(
      _ action: PDFAction, in view: PDFView, origin: PdfPagePositioning.Origin, execute: () -> Void
    ) {
      guard case .displaying = positioning else {
        execute()
        return
      }
      let previous = positioning
      let command = PdfPagePositioning.Command(action, in: view)
      positioning = .applying
      userScroll = nil
      execute()
      positioning = previous
      switch command {
      case .destination(let page):
        land(in: view, target: page, origin: origin)
      case .named(let before, let frame):
        guard view.currentPage !== before else { return }
        if let frame, PdfPagePositioning.continuousFrame(of: before, in: view) == frame { return }
        land(in: view, target: view.currentPage, origin: origin)
      case .presentation:
        notifyPositionedPage(from: view, origin: .presentation)
      }
    }

    private func land(in view: PDFView, target: PDFPage?, origin: PdfPagePositioning.Origin) {
      guard let document = view.document, let page = PdfPagePositioning.visiblePageNumber(target, in: view) else {
        notifyPositionedPage(from: view, origin: .presentation)
        return
      }
      positioning = .displaying(anchor: target)
      reportedNativePage = view.currentPage
      onPageChange(page, document.pageCount, origin)
    }

    func notifyPositionedPage(from view: PDFView, origin: PdfPagePositioning.Origin) {
      guard case .displaying(let anchor) = positioning else { return }
      if case .presentation = origin, PdfPagePositioning.visiblePageNumber(anchor, in: view) != nil { return }
      if case .navigation = origin, let last = PdfPagePositioning.pageAtDocumentEnd(in: view) {
        if anchor !== last { land(in: view, target: last, origin: origin) }
        return
      }
      if case .navigation = origin, view.currentPage === reportedNativePage { return }
      guard let page = PdfPagePositioning.displayedPage(in: view), let document = view.document else { return }
      positioning = .displaying(anchor: nil)
      reportedNativePage = view.currentPage
      onPageChange(page, document.pageCount, origin)
    }

    func handleScroll(in view: PDFView, viewport: CGRect, origin: PdfPagePositioning.Origin) {
      guard case .navigation = origin else { return }
      userScroll = PdfPagePositioning.UserScroll(viewport: viewport, origin: origin)
      notifyPositionedPage(from: view, origin: origin)
    }

    func handleNativePageChange(in view: PDFView, viewport: CGRect?, origin: PdfPagePositioning.Origin) {
      if case .presentation = origin, let userScroll, userScroll.viewport == viewport {
        notifyPositionedPage(from: view, origin: userScroll.origin)
      } else {
        notifyPositionedPage(from: view, origin: origin)
      }
    }
  }
#endif
