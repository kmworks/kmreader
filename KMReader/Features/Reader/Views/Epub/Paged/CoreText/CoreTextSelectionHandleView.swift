#if os(iOS)
  import UIKit

  /// Draggable start/end lollipop handle for a CoreText text selection.
  @MainActor
  final class CoreTextSelectionHandleView: UIView {
    enum Edge {
      case start
      case end
    }

    private static let dotDiameter: CGFloat = 10
    private static let stemWidth: CGFloat = 1.5
    private static let hitSlop: CGFloat = 16

    let edge: Edge
    let panRecognizer: UIPanGestureRecognizer
    var onPan: ((UIPanGestureRecognizer) -> Void)?

    private var stemRect: CGRect = .zero
    private var dotRect: CGRect = .zero

    init(edge: Edge) {
      self.edge = edge
      panRecognizer = UIPanGestureRecognizer()
      super.init(frame: .zero)
      backgroundColor = .clear
      isOpaque = false
      isHidden = true
      isAccessibilityElement = false
      panRecognizer.maximumNumberOfTouches = 1
      panRecognizer.cancelsTouchesInView = false
      panRecognizer.addTarget(self, action: #selector(handlePan(_:)))
      addGestureRecognizer(panRecognizer)
    }

    required init?(coder: NSCoder) {
      fatalError("init(coder:) has not been implemented")
    }

    /// Places the handle along `caret` (inline position) with its bar spanning
    /// `lineSpan` (cross-axis extent of the boundary line), in superview space.
    func place(caret: CGPoint, lineSpan: ClosedRange<CGFloat>, isVertical: Bool) {
      let radius = Self.dotDiameter / 2
      let crossEdge = edge == .start ? lineSpan.upperBound : lineSpan.lowerBound
      let dotOffset = edge == .start ? radius : -radius
      let dotCenter: CGPoint
      let bar: CGRect
      if isVertical {
        dotCenter = CGPoint(x: crossEdge + dotOffset, y: caret.y)
        bar = CGRect(
          x: lineSpan.lowerBound,
          y: caret.y - Self.stemWidth / 2,
          width: max(0, lineSpan.upperBound - lineSpan.lowerBound),
          height: Self.stemWidth
        )
      } else {
        dotCenter = CGPoint(x: caret.x, y: crossEdge + dotOffset)
        bar = CGRect(
          x: caret.x - Self.stemWidth / 2,
          y: lineSpan.lowerBound,
          width: Self.stemWidth,
          height: max(0, lineSpan.upperBound - lineSpan.lowerBound)
        )
      }
      let dot = CGRect(
        x: dotCenter.x - radius,
        y: dotCenter.y - radius,
        width: Self.dotDiameter,
        height: Self.dotDiameter
      )
      let visual = bar.union(dot)
      let newFrame = visual.insetBy(dx: -Self.hitSlop, dy: -Self.hitSlop)
      stemRect = bar.offsetBy(dx: -newFrame.minX, dy: -newFrame.minY)
      dotRect = dot.offsetBy(dx: -newFrame.minX, dy: -newFrame.minY)
      frame = newFrame
      isHidden = false
      setNeedsDisplay()
    }

    override func draw(_ rect: CGRect) {
      let path = UIBezierPath()
      path.append(UIBezierPath(rect: stemRect))
      path.append(UIBezierPath(ovalIn: dotRect))
      UIColor.systemBlue.setFill()
      path.fill()
    }

    /// Distance from `point` (in superview coordinates) to the visible dot or
    /// stem; `0` when the point lies on either. Arbitrates overlapping padded
    /// hit areas between the start and end handles.
    func visualDistance(to point: CGPoint) -> CGFloat {
      let origin = frame.origin
      let stem = stemRect.offsetBy(dx: origin.x, dy: origin.y)
      let dot = dotRect.offsetBy(dx: origin.x, dy: origin.y)
      return min(Self.distance(from: point, to: stem), Self.distance(from: point, to: dot))
    }

    private static func distance(from point: CGPoint, to rect: CGRect) -> CGFloat {
      guard !rect.isEmpty else { return .greatestFiniteMagnitude }
      let dx = max(rect.minX - point.x, 0, point.x - rect.maxX)
      let dy = max(rect.minY - point.y, 0, point.y - rect.maxY)
      return hypot(dx, dy)
    }

    @objc private func handlePan(_ recognizer: UIPanGestureRecognizer) {
      onPan?(recognizer)
    }
  }
#endif
