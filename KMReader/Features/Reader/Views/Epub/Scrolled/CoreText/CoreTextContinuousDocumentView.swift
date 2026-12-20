#if os(iOS)
  import UIKit
  import YueduCoreText

  /// Full-document surface for the scrolled CoreText reader. Selection chrome
  /// and hit-testing stay in document coordinates on this view, while a child
  /// canvas spanning only a bounded window around the visible rect paints the
  /// content so long chapters never allocate a full-height backing store.
  @MainActor
  final class CoreTextContinuousDocumentView: CoreTextSelectableView {
    private static let overscanScreens: CGFloat = 1.5
    private static let recenterMarginScreens: CGFloat = 0.5

    private let canvasView = CanvasView()
    private var paintedDocumentRect: CGRect = .null

    var document: BrowserScrollDocument? {
      didSet {
        paintedDocumentRect = .null
        canvasView.setNeedsDisplay()
      }
    }

    override var searchRange: NSRange? {
      didSet { canvasView.setNeedsDisplay() }
    }

    override var selectionRange: NSRange? {
      didSet { canvasView.setNeedsDisplay() }
    }

    override init(frame: CGRect) {
      super.init(frame: frame)
      backgroundColor = .clear
      canvasView.isUserInteractionEnabled = false
      canvasView.backgroundColor = .clear
      canvasView.contentMode = .redraw
      canvasView.documentView = self
      addSubview(canvasView)
    }

    required init?(coder: NSCoder) {
      fatalError("init(coder:) has not been implemented")
    }

    /// Keeps the painting canvas centered on `visibleRect` (in document
    /// coordinates) and redraws when the viewport nears the painted edge or
    /// new layout arrives.
    func updateVisibleRect(_ visibleRect: CGRect, forceRedraw: Bool = false) {
      guard document != nil, visibleRect.width > 0, visibleRect.height > 0 else {
        canvasView.frame = .zero
        paintedDocumentRect = .null
        return
      }
      let viewportHeight = visibleRect.height
      let margin = viewportHeight * Self.recenterMarginScreens
      let current = paintedDocumentRect
      let covered =
        !current.isNull
        && abs(current.width - visibleRect.width) < 0.5
        && (current.minY <= 0 || visibleRect.minY >= current.minY + margin)
        && (current.maxY >= bounds.height || visibleRect.maxY <= current.maxY - margin)
      if covered && !forceRedraw { return }

      let overscan = viewportHeight * Self.overscanScreens
      let minY = max(0, visibleRect.minY - overscan)
      let maxY = min(max(bounds.height, visibleRect.maxY), visibleRect.maxY + overscan)
      let target = CGRect(x: 0, y: minY, width: visibleRect.width, height: max(1, maxY - minY))
      paintedDocumentRect = target
      canvasView.frame = target
      canvasView.setNeedsDisplay()
    }

    fileprivate func drawCanvas(in context: CGContext, dirtyRect: CGRect) {
      guard let document, !paintedDocumentRect.isNull else { return }
      let dirtyDocumentRect = dirtyRect.offsetBy(dx: paintedDocumentRect.minX, dy: paintedDocumentRect.minY)
      // `items(in:)` translates into `dirtyDocumentRect`'s local space; shift
      // the context to the dirty rect's origin inside the canvas to match.
      let localItems = document.items(in: dirtyDocumentRect)
      context.saveGState()
      context.translateBy(x: dirtyRect.minX, y: dirtyRect.minY)
      CoreTextSelectionRenderer.draw(
        localItems,
        in: context,
        bounds: CGRect(origin: .zero, size: dirtyRect.size),
        searchRange: searchRange,
        selectionRange: selectionRange
      )
      context.restoreGState()
    }

    private final class CanvasView: UIView {
      weak var documentView: CoreTextContinuousDocumentView?

      override func draw(_ rect: CGRect) {
        guard let context = UIGraphicsGetCurrentContext() else { return }
        documentView?.drawCanvas(in: context, dirtyRect: rect)
      }
    }
  }
#endif
