#if os(iOS) || os(macOS)
  import PDFKit

  @MainActor
  enum PdfPagePositioning {
    case displaying(anchor: PDFPage?)
    case pending(page: Int, origin: Origin)
    case applying

    enum Origin: Equatable {
      case presentation
      case navigation(ReaderNavigationAction)
    }

    /// Scrollable geometry of a continuous document along its reading axis, measured
    /// in the scroll view's own coordinate space.
    struct ScrollExtent: Equatable {
      let vertical: Bool
      /// Distance from the scroll view's leading edge.
      let offset: CGFloat
      /// Scrollable travel (content length minus viewport length) along the axis.
      let travel: CGFloat
      /// True when page order runs toward offset 0.
      let reversed: Bool

      var remainingToEnd: CGFloat {
        reversed ? offset : travel - offset
      }

      var isAtEnd: Bool {
        travel > 1 && remainingToEnd <= 1
      }

      func movedTowardEnd(from start: ScrollExtent?) -> Bool {
        guard let start, start.vertical == vertical, start.reversed == reversed,
          abs(start.travel - travel) < 1
        else { return false }
        return remainingToEnd < start.remainingToEnd - 1
      }
    }

    /// One user scroll gesture (a drag with its deceleration, a phased scroll with its
    /// momentum, or a single discrete wheel tick), owning its starting extent.
    struct ActiveScroll {
      let origin: Origin
      let start: ScrollExtent?
    }

    /// A user scroll whose landing PDFKit has not announced yet. Discarded by any
    /// other viewport movement, command, or presentation change, and consumed on use.
    struct PendingScroll {
      let origin: Origin
      let viewport: CGRect
      let nativePage: PDFPage?
      let movedTowardEnd: Bool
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

    #if os(iOS)
      static func scrollExtent(in view: PDFView, scrollView: UIScrollView) -> ScrollExtent? {
        makeScrollExtent(
          in: view,
          viewport: scrollView.bounds,
          contentSize: scrollView.contentSize,
          invertedVerticalAxis: false,
          convertToScrollSpace: { scrollView.convert($0, from: view) }
        )
      }
    #elseif os(macOS)
      static func scrollExtent(in view: PDFView, clipView: NSClipView) -> ScrollExtent? {
        makeScrollExtent(
          in: view,
          viewport: clipView.bounds,
          contentSize: clipView.documentView?.frame.size ?? .zero,
          invertedVerticalAxis: !clipView.isFlipped,
          convertToScrollSpace: { clipView.convert($0, from: view) }
        )
      }
    #endif

    private static func makeScrollExtent(
      in view: PDFView,
      viewport: CGRect,
      contentSize: CGSize,
      invertedVerticalAxis: Bool,
      convertToScrollSpace: (CGRect) -> CGRect
    ) -> ScrollExtent? {
      guard let document = view.document, document.pageCount > 1,
        let firstSpread = spreadFrame(containing: 0, in: view, convertToScrollSpace: convertToScrollSpace),
        let lastSpread = spreadFrame(
          containing: document.pageCount - 1, in: view, convertToScrollSpace: convertToScrollSpace),
        viewport.width > 0, viewport.height > 0
      else { return nil }
      // Reading advances along whichever axis consecutive spreads progress on, never
      // the sideways span of a landscape spread or a zoom pan axis.
      let vertical = abs(lastSpread.midY - firstSpread.midY) >= abs(lastSpread.midX - firstSpread.midX)
      let travel = vertical ? contentSize.height - viewport.height : contentSize.width - viewport.width
      guard travel > 1 else { return nil }
      let inverted = vertical && invertedVerticalAxis
      let rawOffset = vertical ? viewport.minY : viewport.minX
      let offset = inverted ? travel - rawOffset : rawOffset
      let firstMid = vertical ? firstSpread.midY : firstSpread.midX
      let lastMid = vertical ? lastSpread.midY : lastSpread.midX
      return ScrollExtent(
        vertical: vertical, offset: offset, travel: travel, reversed: (lastMid < firstMid) != inverted)
    }

    /// Union frame of the spread holding page `index`, in the scroll view's coordinate
    /// space. Two-up layouts pair pages after an optional solo cover (`displaysAsBook`).
    private static func spreadFrame(
      containing index: Int,
      in view: PDFView,
      convertToScrollSpace: (CGRect) -> CGRect
    ) -> CGRect? {
      guard let document = view.document else { return nil }
      let pageCount = document.pageCount
      let range: Range<Int>
      if view.displayMode == .twoUpContinuous {
        let lead = view.displaysAsBook ? 1 : 0
        if index < lead {
          range = 0..<min(lead, pageCount)
        } else {
          let start = lead + ((index - lead) / 2) * 2
          range = start..<min(start + 2, pageCount)
        }
      } else {
        range = index..<min(index + 1, pageCount)
      }
      var union: CGRect?
      for pageIndex in range {
        guard let page = document.page(at: pageIndex),
          let frame = continuousFrame(of: page, in: view)
        else { continue }
        let converted = convertToScrollSpace(frame)
        union = union?.union(converted) ?? converted
      }
      return union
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
      clearScrollTracking()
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
      clearScrollTracking()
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

    func notifyPositionedPage(
      from view: PDFView,
      origin: PdfPagePositioning.Origin,
      extent: PdfPagePositioning.ScrollExtent? = nil,
      movedTowardEnd: Bool = false
    ) {
      guard case .displaying(let anchor) = positioning else { return }
      let anchorVisible = anchor != nil && PdfPagePositioning.visiblePageNumber(anchor, in: view) != nil
      if case .presentation = origin, anchorVisible {
        // Keep PDFKit's settled page as the baseline so a small reverse scroll does
        // not undo a confirmed landing, such as the document's last page.
        reportedNativePage = view.currentPage
        return
      }
      // PDFKit reports the page in the middle of the viewport; a scroll that moved
      // to the document's trailing end has reached the last page.
      if case .navigation = origin, movedTowardEnd, extent?.isAtEnd == true,
        let document = view.document, let last = document.page(at: document.pageCount - 1),
        PdfPagePositioning.visiblePageNumber(last, in: view) != nil
      {
        reportedNativePage = view.currentPage
        if anchor !== last { land(in: view, target: last, origin: origin) }
        return
      }
      // While a confirmed anchor stays visible, neither an unchanged native page nor
      // PDFKit catching up from a different native page (delayed settlement after an
      // end landing) is a new navigation; track PDFKit's page and keep the anchor.
      let awaitingSettlement = anchor != nil && anchor !== reportedNativePage
      if case .navigation = origin, anchorVisible,
        awaitingSettlement || view.currentPage === reportedNativePage
      {
        reportedNativePage = view.currentPage
        return
      }
      if case .navigation = origin, anchor == nil, view.currentPage === reportedNativePage { return }
      guard let page = PdfPagePositioning.displayedPage(in: view), let document = view.document else { return }
      positioning = .displaying(anchor: nil)
      reportedNativePage = view.currentPage
      onPageChange(page, document.pageCount, origin)
    }

    // MARK: - User scroll tracking

    func beginUserScroll(origin: PdfPagePositioning.Origin, start: PdfPagePositioning.ScrollExtent?) {
      guard case .navigation = origin, case .displaying = positioning else { return }
      activeScroll = PdfPagePositioning.ActiveScroll(origin: origin, start: start ?? lastScrollExtent)
    }

    func endUserScroll() {
      activeScroll = nil
    }

    func clearScrollTracking() {
      activeScroll = nil
      pendingScroll = nil
    }

    /// Observes every viewport movement. A user scroll resolves its landing as it
    /// moves and leaves one pending landing for PDFKit's post-scroll notification;
    /// any other movement discards that pending landing.
    func handleScroll(
      in view: PDFView,
      extent: PdfPagePositioning.ScrollExtent?,
      viewport: CGRect,
      origin: PdfPagePositioning.Origin
    ) {
      defer { lastScrollExtent = extent }
      guard case .displaying = positioning else { return }
      guard case .navigation = origin else {
        pendingScroll = nil
        return
      }
      // Each input action (discrete tick, phased gesture, drag) gets its own baseline;
      // a gesture keeps its baseline through deceleration and momentum.
      if activeScroll?.origin != origin {
        activeScroll = PdfPagePositioning.ActiveScroll(origin: origin, start: lastScrollExtent)
      }
      let movedTowardEnd = extent?.movedTowardEnd(from: activeScroll?.start) ?? false
      pendingScroll = PdfPagePositioning.PendingScroll(
        origin: origin, viewport: viewport, nativePage: view.currentPage, movedTowardEnd: movedTowardEnd)
      notifyPositionedPage(from: view, origin: origin, extent: extent, movedTowardEnd: movedTowardEnd)
    }

    func handleNativePageChange(
      in view: PDFView,
      extent: PdfPagePositioning.ScrollExtent?,
      viewport: CGRect?,
      origin: PdfPagePositioning.Origin
    ) {
      if case .presentation = origin, let pending = pendingScroll,
        pending.viewport == viewport, view.currentPage !== pending.nativePage
      {
        pendingScroll = nil
        notifyPositionedPage(
          from: view, origin: pending.origin, extent: extent, movedTowardEnd: pending.movedTowardEnd)
        return
      }
      let movedTowardEnd = extent?.movedTowardEnd(from: activeScroll?.start) ?? false
      notifyPositionedPage(from: view, origin: origin, extent: extent, movedTowardEnd: movedTowardEnd)
    }
  }
#endif
