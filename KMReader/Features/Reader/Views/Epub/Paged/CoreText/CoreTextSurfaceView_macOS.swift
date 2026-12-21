#if os(macOS)
  import AppKit
  import YueduCoreText

  /// Base AppKit surface for macOS CoreText EPUB content: mouse selection,
  /// standard Edit menu actions (Copy / Select All), Escape to clear selection,
  /// and plain-click forwarding for links and tap zones.
  @MainActor
  class CoreTextSurfaceView_macOS: NSView {
    let selectionController = CoreTextTextSelectionController()

    /// Plain click (no drag) in view coordinates (top-left origin).
    var onClick: ((CGPoint) -> Void)?

    private var searchHighlight: NSRange?

    var searchRange: NSRange? {
      get { searchHighlight }
      set {
        searchHighlight = newValue
        needsDisplay = true
      }
    }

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
      if window == nil { selectionController.clearSelection() }
    }

    func bindSelection(displayList: DisplayList, sourceText: String) {
      selectionController.bind(displayList: displayList, sourceText: sourceText)
      needsDisplay = true
    }

    // MARK: - Mouse

    override func mouseDown(with event: NSEvent) {
      let point = convert(event.locationInWindow, from: nil)
      _ = selectionController.handleMouseDown(
        at: point,
        clickCount: event.clickCount,
        extending: event.modifierFlags.contains(.shift)
      )
    }

    override func mouseDragged(with event: NSEvent) {
      let point = convert(event.locationInWindow, from: nil)
      _ = selectionController.handleMouseDragged(at: point)
    }

    override func mouseUp(with event: NSEvent) {
      let point = convert(event.locationInWindow, from: nil)
      if selectionController.handleMouseUp(at: point) { return }
      if selectionController.hasSelection {
        selectionController.clearSelection()
        return
      }
      onClick?(point)
    }

    override func rightMouseDown(with event: NSEvent) {
      if let menu = selectionController.selectionMenu(in: self) {
        NSMenu.popUpContextMenu(menu, with: event, for: self)
        return
      }
      super.rightMouseDown(with: event)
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
      let anchor =
        selectionController.selectionRects().first ?? CGRect(x: bounds.midX, y: bounds.midY, width: 1, height: 1)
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

    func validateUserInterfaceItem(_ item: any NSValidatedUserInterfaceItem) -> Bool {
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
