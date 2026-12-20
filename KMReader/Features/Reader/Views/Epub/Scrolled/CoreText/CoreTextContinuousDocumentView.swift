#if os(iOS)
  import UIKit
  import YueduCoreText

  /// Full-document surface for the scrolled CoreText reader. Selection chrome
  /// and hit-testing stay in document coordinates on this view, while a child
  /// canvas spanning only a bounded window around the visible rect paints the
  /// content so long chapters never allocate a full-document backing store.
  /// Overscan follows both axes, covering vertical-writing chapters that
  /// scroll horizontally.
  @MainActor
  final class CoreTextContinuousDocumentView: CoreTextSelectableView {
    private static let overscanScreens: CGFloat = 1
    private static let recenterMarginScreens: CGFloat = 0.4

    private let canvasView = CanvasView()
    private var paintedDocumentRect: CGRect = .null
    private var visibleDocumentRect: CGRect = .zero

    var document: BrowserScrollDocument? {
      didSet {
        paintedDocumentRect = .null
        canvasView.setNeedsDisplay()
      }
    }

    /// Authored `html`/`body` canvas background, which viewport snapshots leave
    /// to the scroll host (`docs/ViewportIntegration.md`).
    var pageBackground: BrowserPageBackground? {
      didSet { canvasView.setNeedsDisplay() }
    }

    var pageBackgroundImage: UIImage? {
      didSet { canvasView.setNeedsDisplay() }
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
    /// coordinates) along every scrollable axis, redrawing when the viewport
    /// nears the painted edge or new layout arrives.
    func updateVisibleRect(_ visibleRect: CGRect, forceRedraw: Bool = false) {
      guard document != nil, visibleRect.width > 0, visibleRect.height > 0 else {
        canvasView.frame = .zero
        paintedDocumentRect = .null
        visibleDocumentRect = .zero
        return
      }
      visibleDocumentRect = visibleRect
      let current = paintedDocumentRect
      let covered =
        !current.isNull
        && Self.covers(
          visibleMin: visibleRect.minX, visibleLength: visibleRect.width,
          contentLength: bounds.width, paintedMin: current.minX, paintedMax: current.maxX)
        && Self.covers(
          visibleMin: visibleRect.minY, visibleLength: visibleRect.height,
          contentLength: bounds.height, paintedMin: current.minY, paintedMax: current.maxY)
      if covered {
        if forceRedraw { canvasView.setNeedsDisplay() }
        return
      }

      let xRange = Self.paintRange(
        visibleMin: visibleRect.minX, visibleLength: visibleRect.width, contentLength: bounds.width)
      let yRange = Self.paintRange(
        visibleMin: visibleRect.minY, visibleLength: visibleRect.height, contentLength: bounds.height)
      let target = CGRect(
        x: xRange.lowerBound,
        y: yRange.lowerBound,
        width: max(1, xRange.upperBound - xRange.lowerBound),
        height: max(1, yRange.upperBound - yRange.lowerBound)
      )
      paintedDocumentRect = target
      canvasView.frame = target
      canvasView.setNeedsDisplay()
    }

    private static func covers(
      visibleMin: CGFloat,
      visibleLength: CGFloat,
      contentLength: CGFloat,
      paintedMin: CGFloat,
      paintedMax: CGFloat
    ) -> Bool {
      guard contentLength > visibleLength + 0.5 else {
        return paintedMin <= 0 && paintedMax >= max(contentLength, visibleMin + visibleLength) - 0.5
      }
      let margin = visibleLength * recenterMarginScreens
      return (paintedMin <= 0 || visibleMin >= paintedMin + margin)
        && (paintedMax >= contentLength || visibleMin + visibleLength <= paintedMax - margin)
    }

    private static func paintRange(
      visibleMin: CGFloat,
      visibleLength: CGFloat,
      contentLength: CGFloat
    ) -> ClosedRange<CGFloat> {
      let upperContent = max(contentLength, visibleMin + visibleLength)
      guard contentLength > visibleLength + 0.5 else { return 0...upperContent }
      let overscan = visibleLength * overscanScreens
      let lower = max(0, visibleMin - overscan)
      let upper = min(upperContent, visibleMin + visibleLength + overscan)
      return lower...max(lower + 1, upper)
    }

    fileprivate func drawCanvas(in context: CGContext, dirtyRect: CGRect) {
      guard let document, !paintedDocumentRect.isNull else { return }
      let dirtyDocumentRect = dirtyRect.offsetBy(dx: paintedDocumentRect.minX, dy: paintedDocumentRect.minY)
      drawPageBackground(in: context, dirtyDocumentRect: dirtyDocumentRect)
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

    /// Paints a scrolling (non-fixed) authored background image in document
    /// coordinates, anchored at the document origin and sized to the viewport so
    /// tile phase never jumps when the canvas recenters. The background color and
    /// fixed images are drawn by the host behind the scroll view.
    private func drawPageBackground(in context: CGContext, dirtyDocumentRect: CGRect) {
      guard let pageBackground, !pageBackground.isFixed,
        let image = pageBackgroundImage
      else { return }
      let viewportSize = visibleDocumentRect.isEmpty ? paintedDocumentRect.size : visibleDocumentRect.size
      guard let pageTiling = pageBackground.imageTiling(for: image.size, onPageOf: viewportSize) else { return }
      // `imageTiling` clips to one viewport; a repeating background spans the
      // whole document along each axis it repeats on.
      let baseClip = pageTiling.clip
      let clip = CGRect(
        x: pageTiling.repeatsX ? 0 : baseClip.minX,
        y: pageTiling.repeatsY ? 0 : baseClip.minY,
        width: pageTiling.repeatsX ? max(bounds.width, baseClip.maxX) : baseClip.width,
        height: pageTiling.repeatsY ? max(bounds.height, baseClip.maxY) : baseClip.height
      )
      let tiling = BackgroundTiling(
        tile: pageTiling.tile, repeatsX: pageTiling.repeatsX, repeatsY: pageTiling.repeatsY, clip: clip)
      context.saveGState()
      context.translateBy(x: -paintedDocumentRect.minX, y: -paintedDocumentRect.minY)
      context.clip(to: dirtyDocumentRect.intersection(tiling.clip))
      tiling.forEachTile(in: dirtyDocumentRect) { tile in
        image.draw(in: tile)
      }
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
