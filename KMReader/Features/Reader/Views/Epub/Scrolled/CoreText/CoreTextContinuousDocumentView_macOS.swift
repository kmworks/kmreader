#if os(macOS)
  import AppKit
  import YueduCoreText
  import YueduCoreTextTypography

  /// Full-document surface for the macOS scrolled CoreText reader. AppKit's
  /// `NSClipView` only asks non-layer-backed document views to draw newly exposed
  /// dirty rects while scrolling, so memory stays bounded without tiling.
  @MainActor
  final class CoreTextContinuousDocumentView_macOS: CoreTextSurfaceView_macOS {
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

    override func draw(_ dirtyRect: NSRect) {
      guard let document, let context = NSGraphicsContext.current?.cgContext else { return }
      drawPageBackground(in: context, dirtyRect: dirtyRect)
      // `items(in:)` translates into `dirtyRect`'s local space; shift the context
      // back to `dirtyRect.origin` so document coordinates land in place.
      let localItems = document.items(in: dirtyRect)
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
      guard let image = pageBackgroundImage,
        let cgImage = image.cgImage(forProposedRect: nil, context: nil, hints: nil)
      else { return }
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
      context.saveGState()
      context.clip(to: dirtyRect.intersection(clip))
      tiling.forEachTile(in: dirtyRect) { tile in
        context.draw(cgImage, in: tile)
      }
      context.restoreGState()
    }
  }
#endif
