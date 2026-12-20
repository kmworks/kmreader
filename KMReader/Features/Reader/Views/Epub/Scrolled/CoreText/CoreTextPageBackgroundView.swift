#if os(iOS)
  import UIKit
  import YueduCoreText

  /// Draws a chapter's authored `html`/`body` canvas background color and
  /// `background-attachment: fixed` image behind the scroll view, covering the
  /// reader margins, so fixed backgrounds never repaint scrolling text.
  @MainActor
  final class CoreTextPageBackgroundView: UIView {
    var pageBackground: BrowserPageBackground? {
      didSet { updateVisibility() }
    }

    var backgroundImage: UIImage? {
      didSet { updateVisibility() }
    }

    override init(frame: CGRect) {
      super.init(frame: frame)
      contentMode = .redraw
    }

    required init?(coder: NSCoder) {
      fatalError("init(coder:) has not been implemented")
    }

    private func updateVisibility() {
      let hasColor = pageBackground?.color != nil
      let hasFixedImage = pageBackground?.isFixed == true && backgroundImage != nil
      isHidden = !(hasColor || hasFixedImage)
      setNeedsDisplay()
    }

    override func draw(_ rect: CGRect) {
      guard let context = UIGraphicsGetCurrentContext(), let pageBackground else { return }
      if let color = pageBackground.color {
        context.setFillColor(color.cgColor)
        context.fill(rect)
      }
      guard pageBackground.isFixed, let backgroundImage,
        let tiling = pageBackground.imageTiling(for: backgroundImage.size, onPageOf: bounds.size)
      else { return }
      context.saveGState()
      context.clip(to: rect.intersection(tiling.clip))
      tiling.forEachTile(in: rect) { tile in
        backgroundImage.draw(in: tile)
      }
      context.restoreGState()
    }
  }
#endif
