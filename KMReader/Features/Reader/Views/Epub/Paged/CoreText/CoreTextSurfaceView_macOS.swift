#if os(macOS)
  import AppKit
  import YueduCoreText

  /// Base AppKit surface for macOS CoreText EPUB content: mouse selection,
  /// standard Edit menu actions (Copy / Select All), Escape to clear selection,
  /// link clicks, and tap zones (delayed on text so double-click selects words).
  @MainActor
  class CoreTextSurfaceView_macOS: NSView, NSUserInterfaceValidations {
    let selectionController = CoreTextTextSelectionController()

    /// Returns `true` when a plain click hit a link (handled immediately).
    var onLinkClick: ((CGPoint) -> Bool)?
    /// Tap-zone action for a plain click in view coordinates (top-left origin).
    var onTapZone: ((CGPoint) -> Void)?

    private var searchHighlight: NSRange?
    private var pendingTapWorkItem: DispatchWorkItem?

    var searchRange: NSRange? {
      get { searchHighlight }
      set {
        searchHighlight = newValue
        needsDisplay = true
      }
    }

    /// Offset from this view's origin to the document's origin (narrow vertical chapters).
    var selectionOriginOffset: CGPoint { .zero }

    override var isFlipped: Bool { true }
    override var acceptsFirstResponder: Bool { true }

    override init(frame frameRect: NSRect) {
      super.init(frame: frameRect)
      selectionController.onSelectionChange = { [weak self] _ in
        self?.needsDisplay = true
      }
      selectionController.onActiveChange = { [weak self] active in
        guard let self else { return }
        if active {
          window?.makeFirstResponder(self)
        } else if window?.firstResponder === self {
          window?.makeFirstResponder(nil)
        }
      }
    }

    required init?(coder: NSCoder) {
      fatalError("init(coder:) has not been implemented")
    }

    override func viewDidMoveToWindow() {
      super.viewDidMoveToWindow()
      selectionController.notificationWindow = window
      if window == nil {
        cancelPendingTap()
        selectionController.clearSelection()
      }
    }

    func bindSelection(displayList: DisplayList, sourceText: String) {
      cancelPendingTap()
      selectionController.bind(displayList: displayList, sourceText: sourceText)
      needsDisplay = true
    }

    func cancelPendingTap() {
      pendingTapWorkItem?.cancel()
      pendingTapWorkItem = nil
    }

    // MARK: - Mouse

    private func selectionPoint(for event: NSEvent) -> CGPoint {
      let point = convert(event.locationInWindow, from: nil)
      let offset = selectionOriginOffset
      return CGPoint(x: point.x - offset.x, y: point.y - offset.y)
    }

    override func mouseDown(with event: NSEvent) {
      if event.clickCount >= 2 { cancelPendingTap() }
      _ = selectionController.handleMouseDown(
        at: selectionPoint(for: event),
        clickCount: event.clickCount,
        extending: event.modifierFlags.contains(.shift)
      )
    }

    override func mouseDragged(with event: NSEvent) {
      _ = selectionController.handleMouseDragged(at: selectionPoint(for: event))
    }

    override func mouseUp(with event: NSEvent) {
      let point = convert(event.locationInWindow, from: nil)
      if selectionController.handleMouseUp(at: selectionPoint(for: event)) { return }
      if selectionController.hasSelection {
        selectionController.clearSelection()
        return
      }
      if onLinkClick?(point) == true { return }
      if selectionController.isText(at: selectionPoint(for: event)) {
        // Wait out a possible double/triple click on text before turning the page.
        cancelPendingTap()
        let work = DispatchWorkItem { [weak self] in
          self?.pendingTapWorkItem = nil
          self?.onTapZone?(point)
        }
        pendingTapWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + NSEvent.doubleClickInterval, execute: work)
      } else {
        onTapZone?(point)
      }
    }

    override func menu(for event: NSEvent) -> NSMenu? {
      selectionController.selectionMenu(in: self) ?? super.menu(for: event)
    }

    // MARK: - Responder actions

    @objc func copy(_ sender: Any?) {
      selectionController.copySelection()
    }

    @objc override func selectAll(_ sender: Any?) {
      selectionController.selectAll()
    }

    @objc func shareSelection(_ sender: Any?) {
      guard let text = selectionController.selectedPlainText else { return }
      let picker = NSSharingServicePicker(items: [text])
      let visible = visibleRect
      let offset = selectionOriginOffset
      let anchor =
        selectionController.selectionRects()
        .map { $0.offsetBy(dx: offset.x, dy: offset.y) }
        .first { $0.intersects(visible) }
        ?? CGRect(x: visible.midX, y: visible.midY, width: 1, height: 1)
      picker.show(relativeTo: anchor, of: self, preferredEdge: .minY)
    }

    override func cancelOperation(_ sender: Any?) {
      if selectionController.hasSelection {
        selectionController.clearSelection()
        return
      }
      super.cancelOperation(sender)
    }

    override func keyDown(with event: NSEvent) {
      if event.keyCode == 53, selectionController.hasSelection {
        selectionController.clearSelection()
        return
      }
      super.keyDown(with: event)
    }

    @objc func validateUserInterfaceItem(_ item: any NSValidatedUserInterfaceItem) -> Bool {
      switch item.action {
      case #selector(copy(_:)), #selector(shareSelection(_:)):
        return selectionController.selectedPlainText != nil
      case #selector(selectAll(_:)):
        return true
      default:
        return true
      }
    }
  }
#endif
