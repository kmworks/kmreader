#if os(iOS) || os(macOS)
  import PDFKit

  @MainActor
  enum PdfPagePositioning {
    case displaying(anchor: PDFPage?)
    /// `point` is the place on the page, in page space, to put at the viewport's
    /// leading corner; nil starts at the top of the page.
    case pending(page: Int, point: CGPoint? = nil, origin: Origin)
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

      func sharesGeometry(with other: ScrollExtent?) -> Bool {
        guard let other else { return false }
        return other.vertical == vertical && other.reversed == reversed && abs(other.travel - travel) < 1
      }
    }

    /// One user scroll gesture (a drag with its deceleration, a phased scroll with its
    /// momentum, or a single discrete wheel tick), tracking the furthest distance from
    /// the document's trailing end it has reached so returning to the end still counts.
    struct ActiveScroll {
      let origin: Origin
      var reference: ScrollExtent?
      var furthestRemaining: CGFloat?

      mutating func observe(_ extent: ScrollExtent?) {
        guard let extent else { return }
        guard extent.sharesGeometry(with: reference) else {
          reference = extent
          furthestRemaining = extent.remainingToEnd
          return
        }
        furthestRemaining = max(furthestRemaining ?? extent.remainingToEnd, extent.remainingToEnd)
      }

      func movedTowardEnd(at extent: ScrollExtent?) -> Bool {
        guard let extent, extent.travel > 1, extent.sharesGeometry(with: reference), let furthestRemaining else {
          return false
        }
        return extent.remainingToEnd < furthestRemaining - 1
      }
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
      guard let document = view.readerDocument, let page, page.document === document,
        let index = document.readingIndex(of: page)
      else { return nil }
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

    /// Pages laid out together as one spread. Two-up layouts pair pages after an
    /// optional solo cover (`displaysAsBook`).
    private static func spreadRange(containing index: Int, in view: PDFView) -> Range<Int> {
      let pageCount = view.document?.pageCount ?? 0
      guard view.displayMode == .twoUpContinuous else { return index..<min(index + 1, pageCount) }
      let lead = view.displaysAsBook ? 1 : 0
      if index < lead { return 0..<min(lead, pageCount) }
      let start = lead + ((index - lead) / 2) * 2
      return start..<min(start + 2, pageCount)
    }

    /// The spread at the viewport's center in a continuous layout, used to tell PDFKit
    /// settling within a spread from the reader scrolling to another one.
    static func centeredSpread(in view: PDFView) -> Range<Int>? {
      switch view.displayMode {
      case .singlePageContinuous, .twoUpContinuous: break
      default: return nil
      }
      guard let document = view.readerDocument, document.pageCount > 0, !view.bounds.isEmpty,
        let page = view.page(for: CGPoint(x: view.bounds.midX, y: view.bounds.midY), nearest: true),
        let index = document.readingIndex(of: page)
      else { return nil }
      return spreadRange(containing: index, in: view)
    }

    static func centeredSpreadContains(_ page: PDFPage?, in view: PDFView) -> Bool {
      guard let document = view.readerDocument, let page, page.document === document,
        let index = document.readingIndex(of: page), let spread = centeredSpread(in: view)
      else { return false }
      return spread.contains(index)
    }

    /// Union frame of the spread holding page `index`, in the scroll view's coordinate space.
    private static func spreadFrame(
      containing index: Int,
      in view: PDFView,
      convertToScrollSpace: (CGRect) -> CGRect
    ) -> CGRect? {
      guard let document = view.readerDocument else { return nil }
      let range = spreadRange(containing: index, in: view)
      var union: CGRect?
      for pageIndex in range {
        guard let page = document.page(atReadingIndex: pageIndex),
          let frame = continuousFrame(of: page, in: view)
        else { continue }
        let converted = convertToScrollSpace(frame)
        union = union?.union(converted) ?? converted
      }
      return union
    }

    /// PDFKit puts a destination at the viewport's left edge and keeps it inside its page, so
    /// aim at whichever page belongs there when the point is at the right edge.
    private static func destination(
      bringing point: CGPoint, on page: PDFPage, toRightEdgeOf view: PDFView
    ) -> PDFDestination {
      var corner = view.convert(point, from: page)
      corner.x -= view.bounds.width
      let leftmost = view.page(for: corner, nearest: true) ?? page
      return PDFDestination(page: leftmost, at: view.convert(corner, to: leftmost))
    }

    /// The page a continuous layout is showing: a confirmed anchor while it is visible,
    /// otherwise the page in the middle of the viewport, which PDFKit may announce late.
    static func shownPage(anchor: PDFPage?, in view: PDFView) -> PDFPage? {
      if let anchor, visiblePageNumber(anchor, in: view) != nil { return anchor }
      if centeredSpreadContains(view.currentPage, in: view) { return view.currentPage }
      return centeredSpread(in: view).flatMap { view.readerDocument?.page(atReadingIndex: $0.lowerBound) }
    }

    /// The point of `page` nearest to the viewport's leading corner, in page space.
    static func leadingPoint(of page: PDFPage, in view: PDFView) -> CGPoint? {
      guard let frame = continuousFrame(of: page, in: view) else { return nil }
      #if os(iOS)
        let top = view.bounds.minY
      #else
        let top = view.isFlipped ? view.bounds.minY : view.bounds.maxY
      #endif
      let corner = CGPoint(
        x: min(max(view.bounds.minX, frame.minX), frame.maxX),
        y: min(max(top, frame.minY), frame.maxY))
      return view.convert(corner, to: page)
    }

    static func apply(page: Int, point: CGPoint?, to view: PDFView) -> PDFPage? {
      guard let document = view.readerDocument, document.pageCount > 0,
        let target = document.page(atReadingIndex: min(max(0, page - 1), document.pageCount - 1))
      else { return nil }
      let bounds = target.bounds(for: view.displayBox)
      let destination: PDFDestination
      if let point {
        // `leadingPoint` measured the viewport's left edge, where PDFKit lands a destination.
        destination = PDFDestination(page: target, at: point)
      } else {
        let start = CGPoint(x: document.isReversed ? bounds.maxX : bounds.minX, y: bounds.maxY)
        destination =
          document.isReversed
          ? Self.destination(bringing: start, on: target, toRightEdgeOf: view)
          : PDFDestination(page: target, at: start)
      }
      destination.zoom = kPDFDestinationUnspecifiedValue
      view.go(to: destination)
      return target
    }
  }

  extension PDFView {
    var readerDocument: ReaderPDFDocument? { document as? ReaderPDFDocument }
  }

  extension PdfDocumentView.Coordinator {
    /// PDFKit shifts a continuous layout every time its viewport changes size, before the
    /// view lays out. Take the shown place first, so `position(in:)` can put it back.
    func viewportWillResize(in view: PDFView) {
      guard case .displaying(let anchor) = positioning, let document = view.readerDocument,
        let page = PdfPagePositioning.shownPage(anchor: anchor, in: view),
        let index = document.readingIndex(of: page),
        let point = PdfPagePositioning.leadingPoint(of: page, in: view)
      else { return }
      // A scroll PDFKit has not announced yet ends here, on the page it reached.
      let origin = pendingScroll?.origin ?? .presentation
      positioning = .pending(page: index + 1, point: point, origin: origin)
      clearScrollTracking()
    }

    func position(in view: PDFView) {
      guard case .pending(let target, let point, let origin) = positioning, !view.bounds.isEmpty, view.document != nil
      else {
        return
      }
      positioning = .applying
      clearScrollTracking()
      let page = PdfPagePositioning.apply(page: target, point: point, to: view)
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
      anchorSpread = PdfPagePositioning.centeredSpread(in: view)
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
        // Keep PDFKit's settled page and centered spread as the baseline so a small
        // reverse scroll does not undo a confirmed landing after a resize or layout.
        reportedNativePage = view.currentPage
        anchorSpread = PdfPagePositioning.centeredSpread(in: view)
        return
      }
      // PDFKit reports the page in the middle of the viewport; a scroll that moved
      // to the document's trailing end has reached the last page.
      if case .navigation = origin, movedTowardEnd, extent?.isAtEnd == true,
        let document = view.readerDocument, let last = document.page(atReadingIndex: document.pageCount - 1),
        PdfPagePositioning.visiblePageNumber(last, in: view) != nil
      {
        reportedNativePage = view.currentPage
        if anchor !== last { land(in: view, target: last, origin: origin) }
        return
      }
      // While a confirmed anchor stays visible, PDFKit catching up within the same
      // centered spread (delayed settlement after an end landing) is not a new
      // navigation, nor is an unchanged native page unless the reader has moved to
      // another spread that contains it.
      let spreadChanged = anchorSpread != nil && PdfPagePositioning.centeredSpread(in: view) != anchorSpread
      let awaitingSettlement = anchor != nil && anchor !== reportedNativePage && anchorSpread != nil && !spreadChanged
      let unchangedNativePage =
        view.currentPage === reportedNativePage
        && !(spreadChanged && PdfPagePositioning.centeredSpreadContains(view.currentPage, in: view))
      if case .navigation = origin, anchorVisible, awaitingSettlement || unchangedNativePage {
        reportedNativePage = view.currentPage
        return
      }
      if case .navigation = origin, anchor == nil, view.currentPage === reportedNativePage { return }
      guard let page = PdfPagePositioning.displayedPage(in: view), let document = view.document else { return }
      positioning = .displaying(anchor: nil)
      anchorSpread = nil
      reportedNativePage = view.currentPage
      onPageChange(page, document.pageCount, origin)
    }

    // MARK: - User scroll tracking

    func beginUserScroll(origin: PdfPagePositioning.Origin, start: PdfPagePositioning.ScrollExtent?) {
      guard case .navigation = origin, case .displaying = positioning else { return }
      let reference = start ?? lastScrollExtent
      activeScroll = PdfPagePositioning.ActiveScroll(
        origin: origin, reference: reference, furthestRemaining: reference?.remainingToEnd)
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
        // A presentation-driven viewport change (resize, layout) moves the baseline a
        // visible anchor is measured against, even when PDFKit posts no page change.
        if case .displaying(let anchor) = positioning, anchor != nil,
          PdfPagePositioning.visiblePageNumber(anchor, in: view) != nil
        {
          reportedNativePage = view.currentPage
          anchorSpread = PdfPagePositioning.centeredSpread(in: view)
        }
        return
      }
      // Each input action (discrete tick, phased gesture, drag) gets its own baseline;
      // a gesture keeps its baseline through deceleration and momentum.
      if activeScroll?.origin != origin {
        activeScroll = PdfPagePositioning.ActiveScroll(
          origin: origin, reference: lastScrollExtent ?? extent,
          furthestRemaining: (lastScrollExtent ?? extent)?.remainingToEnd)
      }
      activeScroll?.observe(extent)
      let movedTowardEnd = activeScroll?.movedTowardEnd(at: extent) ?? false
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
      let movedTowardEnd = activeScroll?.movedTowardEnd(at: extent) ?? false
      notifyPositionedPage(from: view, origin: origin, extent: extent, movedTowardEnd: movedTowardEnd)
    }
  }
#endif
