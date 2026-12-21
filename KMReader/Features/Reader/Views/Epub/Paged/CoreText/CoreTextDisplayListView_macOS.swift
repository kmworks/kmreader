#if os(macOS)
  import AppKit
  import YueduCoreText

  /// Draws one CoreText EPUB page on macOS and turns horizontal trackpad swipes
  /// into page-turn requests.
  @MainActor
  final class CoreTextDisplayListView_macOS: CoreTextSurfaceView_macOS {
    /// Horizontal trackpad swipe: negative = leftward finger movement, positive = rightward.
    var onHorizontalSwipe: ((CGFloat) -> Void)?

    private var swipeAccumulator: CGFloat = 0
    private var didTriggerSwipe = false

    var displayList: DisplayList? {
      didSet { needsDisplay = true }
    }

    override func draw(_ dirtyRect: NSRect) {
      guard let displayList, let context = NSGraphicsContext.current?.cgContext else { return }
      CoreTextSelectionRenderer.draw(
        displayList,
        in: context,
        bounds: dirtyRect,
        searchRange: searchRange,
        selectionRange: selectionController.selectedRange
      )
    }

    override func scrollWheel(with event: NSEvent) {
      // Trackpad gestures carry phase information; mouse wheels do not.
      guard !event.phase.isEmpty || !event.momentumPhase.isEmpty else {
        super.scrollWheel(with: event)
        return
      }
      if event.phase.contains(.began) {
        swipeAccumulator = 0
        didTriggerSwipe = false
      }
      // AppKit's uninverted convention is +1 = swipe left (NSEvent.h); natural scrolling
      // already inverts the delta to follow the finger, so only uninverted deltas flip.
      let deltaX = event.isDirectionInvertedFromDevice ? event.scrollingDeltaX : -event.scrollingDeltaX
      let deltaY = event.isDirectionInvertedFromDevice ? event.scrollingDeltaY : -event.scrollingDeltaY
      let isHorizontal = abs(deltaX) > abs(deltaY)
      if event.phase.contains(.changed), isHorizontal, !didTriggerSwipe {
        swipeAccumulator += deltaX
        if abs(swipeAccumulator) >= 40 {
          didTriggerSwipe = true
          onHorizontalSwipe?(swipeAccumulator)
        }
      }
      if event.phase.contains(.ended) || event.phase.contains(.cancelled) {
        swipeAccumulator = 0
        didTriggerSwipe = false
      }
    }
  }
#endif
