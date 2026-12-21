#if os(macOS)
  import AppKit
  import YueduCoreText
  import YueduCoreTextTypography

  /// Full-document surface for the macOS scrolled CoreText reader. Drawing is
  /// clipped to the dirty rect `NSClipView` asks for, and vertical-rl chapters
  /// narrower than the viewport are right-aligned via `contentInsetX` so the
  /// clip view's bounds always start at zero.
  @MainActor
  final class CoreTextContinuousDocumentView_macOS: CoreTextSurfaceView_macOS {
    /// Leading empty space before a narrow vertical-rl document's first column.
    var contentInsetX: CGFloat = 0 {
      didSet { needsDisplay = true }
    }

    override var selectionOriginOffset: CGPoint { CGPoint(x: contentInsetX, y: 0) }

    var document: BrowserScrollDocument? {
      didSet { needsDisplay = true }
    }

    var pageBackground: BrowserPageBackground? {
      didSet { needsDisplay = true }
    }

    var pageBackgroundImage: PlatformImage? {
      didSet { needsDisplay = true }
    }

    /// Redraws fixed backgrounds when the clip view scrolls.
    func visibleRectDidChange() {
      if pageBackground?.isFixed == true, pageBackgroundImage != nil {
        needsDisplay = true
      }
    }

    override func autoscroll(with event: NSEvent) -> Bool {
      let scrolled = super.autoscroll(with: event)
      if scrolled {
        selectionController.updateDragAfterAutoscroll(to: selectionPointForAutoscroll(event))
      }
      return scrolled
    }

    private func selectionPointForAutoscroll(_ event: NSEvent) -> CGPoint {
      let point = convert(event.locationInWindow, from: nil)
      return CGPoint(x: point.x - contentInsetX, y: point.y)
    }

    override func draw(_ dirtyRect: NSRect) {
      guard let document, let context = NSGraphicsContext.current?.cgContext else { return }
      drawPageBackground(in: context, dirtyRect: dirtyRect)
      let documentDirtyRect = dirtyRect.offsetBy(dx: -contentInsetX, dy: 0)
      // `items(in:)` translates into `documentDirtyRect`'s local space; shifting
      // by `dirtyRect.origin` places it back at `contentInsetX` in this view.
      let localItems = document.items(in: documentDirtyRect)
      context.saveGState()
      context.translateBy(x: dirtyRect.minX, y: dirtyRect.minY)
      CoreTextSelectionRenderer.draw(
        localItems,
        in: context,
        bounds: CGRect(origin: .zero, size: dirtyRect.size),
        searchRange: searchRange,
        selectionRange: selectionController.selectedRange
      )
      context.restoreGState()
    }

    private func drawPageBackground(in context: CGContext, dirtyRect: CGRect) {
      guard let pageBackground else { return }
      if let color = pageBackground.color {
        context.saveGState()
        context.setFillColor(color.cgColor)
        context.fill(dirtyRect)
        context.restoreGState()
      }
      guard let image = pageBackgroundImage else { return }
      let viewport = visibleRect
      let anchorOrigin = pageBackground.isFixed ? viewport.origin : .zero
      let viewportSize = viewport.isEmpty ? bounds.size : viewport.size
      guard let pageTiling = pageBackground.imageTiling(for: image.size, onPageOf: viewportSize) else { return }
      let baseClip = pageTiling.clip.offsetBy(dx: anchorOrigin.x, dy: anchorOrigin.y)
      let clip = CGRect(
        x: pageTiling.repeatsX ? 0 : baseClip.minX,
        y: pageTiling.repeatsY ? 0 : baseClip.minY,
        width: pageTiling.repeatsX ? max(bounds.width, baseClip.maxX) : baseClip.width,
        height: pageTiling.repeatsY ? max(bounds.height, baseClip.maxY) : baseClip.height
      )
      let tiling = BackgroundTiling(
        tile: pageTiling.tile.offsetBy(dx: anchorOrigin.x, dy: anchorOrigin.y),
        repeatsX: pageTiling.repeatsX,
        repeatsY: pageTiling.repeatsY,
        clip: clip
      )
      // `NSImage.draw(in:)` respects this view's flipped coordinate system (raw
      // `CGContext.draw(_:in:)` would paint the image upside down).
      NSGraphicsContext.saveGraphicsState()
      NSBezierPath(rect: dirtyRect.intersection(clip)).addClip()
      tiling.forEachTile(in: dirtyRect) { tile in
        image.draw(in: tile)
      }
      NSGraphicsContext.restoreGraphicsState()
    }
  }
#endif
