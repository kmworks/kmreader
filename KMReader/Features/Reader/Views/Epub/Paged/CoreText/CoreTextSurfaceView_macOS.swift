#if os(macOS)
  import AppKit
  import AVFoundation
  import NaturalLanguage
  import YueduCoreText

  /// Base AppKit surface for macOS CoreText EPUB content: mouse selection,
  /// selection actions (Look Up / Translate / Copy / Share / Speak / Select All
  /// plus Services), Escape to clear selection, link clicks, and tap zones
  /// (delayed on text so double-click selects words).
  @MainActor
  class CoreTextSurfaceView_macOS: NSView, NSUserInterfaceValidations, NSServicesMenuRequestor {
    let selectionController = CoreTextTextSelectionController()

    /// Returns `true` when a plain click hit a link (handled immediately).
    var onLinkClick: ((CGPoint) -> Bool)?
    /// Tap-zone action for a plain click, in viewport-relative points captured at click time.
    var onTapZone: ((CGPoint) -> Void)?
    /// Called when this view finishes a live resize (window or split-view divider).
    var onDidEndLiveResize: (() -> Void)?
    /// Presents the system translation popover for the current selection (macOS 14.4+).
    weak var translationPresenter: CoreTextTranslationPresenter?
    /// View whose coordinate space hosts `.translationPresentation` (the controller's root view).
    weak var translationAnchorView: NSView?
    /// BCP-47 publication language used to pick the speech voice when available.
    var speechLanguage: String?

    private var searchHighlight: NSRange?
    private var pendingTapWorkItem: DispatchWorkItem?
    private let speechSynthesizer = AVSpeechSynthesizer()

    var supportsTranslation: Bool {
      translationPresenter != nil && CoreTextTranslationPresenter.isSupported
    }

    var isSpeakingSelection: Bool {
      speechSynthesizer.isSpeaking
    }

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

    override func viewWillMove(toWindow newWindow: NSWindow?) {
      // Clear while `notificationWindow` still points at the old window so its
      // keyboard handler receives `.readerTextSelectionDidDismiss`.
      if newWindow == nil {
        cancelPendingTap()
        speechSynthesizer.stopSpeaking(at: .immediate)
        selectionController.clearSelection()
      }
      super.viewWillMove(toWindow: newWindow)
    }

    override func viewDidMoveToWindow() {
      super.viewDidMoveToWindow()
      selectionController.notificationWindow = window
    }

    override func viewDidEndLiveResize() {
      super.viewDidEndLiveResize()
      onDidEndLiveResize?()
    }

    /// Rebinds selection geometry; does not cancel pending taps (snapshots rebind often).
    func bindSelection(displayList: DisplayList, sourceText: String) {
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
      cancelPendingTap()
      _ = selectionController.handleMouseDown(
        at: selectionPoint(for: event),
        clickCount: event.clickCount,
        extending: event.modifierFlags.contains(.shift)
      )
    }

    override func mouseDragged(with event: NSEvent) {
      if selectionController.handleMouseDragged(at: selectionPoint(for: event)) {
        autoscroll(with: event)
      }
    }

    override func mouseUp(with event: NSEvent) {
      let point = convert(event.locationInWindow, from: nil)
      if selectionController.handleMouseUp(at: selectionPoint(for: event)) { return }
      if selectionController.hasSelection {
        selectionController.clearSelection()
        return
      }
      if onLinkClick?(point) == true { return }
      let viewportPoint = CGPoint(x: point.x - visibleRect.minX, y: point.y - visibleRect.minY)
      if selectionController.isText(at: selectionPoint(for: event)) {
        // Wait out a possible double/triple click on text before turning the page.
        cancelPendingTap()
        let work = DispatchWorkItem { [weak self] in
          self?.pendingTapWorkItem = nil
          self?.onTapZone?(viewportPoint)
        }
        pendingTapWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + NSEvent.doubleClickInterval, execute: work)
      } else {
        onTapZone?(viewportPoint)
      }
    }

    override func menu(for event: NSEvent) -> NSMenu? {
      selectionController.selectionMenu(in: self) ?? super.menu(for: event)
    }

    // MARK: - Responder actions

    @objc func lookUpSelection(_ sender: Any?) {
      guard let text = selectionController.selectedPlainText, let range = selectionController.selectedRange else {
        return
      }
      let anchor = selectionAnchorRect()
      let style = selectionController.lookupStyle(for: range, anchorRect: anchor, offset: selectionOriginOffset)
      let font = style?.font ?? NSFont.systemFont(ofSize: NSFont.systemFontSize)
      let attributed = NSAttributedString(string: text, attributes: [.font: font])
      let baselineOrigin = style?.baselineOrigin ?? CGPoint(x: anchor.minX, y: anchor.maxY)
      showDefinition(
        for: attributed,
        range: NSRange(location: 0, length: attributed.length),
        options: nil,
        baselineOriginProvider: { _ in baselineOrigin }
      )
    }

    @objc func translateSelection(_ sender: Any?) {
      guard let text = selectionController.selectedPlainText, let anchor = selectionAnchorInRootView() else { return }
      translationPresenter?.present(text, anchor: anchor)
    }

    @objc func startSpeaking(_ sender: Any?) {
      guard let text = selectionController.selectedPlainText else { return }
      speechSynthesizer.stopSpeaking(at: .immediate)
      let utterance = AVSpeechUtterance(string: text)
      utterance.voice = Self.speechVoice(for: text, publicationLanguage: speechLanguage)
      speechSynthesizer.speak(utterance)
    }

    private static func speechVoice(for text: String, publicationLanguage: String?) -> AVSpeechSynthesisVoice? {
      if let publicationLanguage, let voice = AVSpeechSynthesisVoice(language: publicationLanguage) {
        return voice
      }
      let recognizer = NLLanguageRecognizer()
      recognizer.processString(text)
      guard let language = recognizer.dominantLanguage else { return nil }
      return AVSpeechSynthesisVoice(language: language.rawValue)
    }

    @objc func stopSpeaking(_ sender: Any?) {
      speechSynthesizer.stopSpeaking(at: .immediate)
    }

    @objc func copy(_ sender: Any?) {
      selectionController.copySelection()
    }

    @objc override func selectAll(_ sender: Any?) {
      selectionController.selectAll()
    }

    @objc func shareSelection(_ sender: Any?) {
      guard let text = selectionController.selectedPlainText else { return }
      let picker = NSSharingServicePicker(items: [text])
      picker.show(relativeTo: selectionAnchorRect(), of: self, preferredEdge: .minY)
    }

    /// First visible selection rect in view coordinates, clipped to `visibleRect`.
    private func selectionAnchorRect() -> CGRect {
      let visible = visibleRect
      let offset = selectionOriginOffset
      let clipped = selectionController.selectionRects()
        .lazy
        .map { $0.offsetBy(dx: offset.x, dy: offset.y).intersection(visible) }
        .first { !$0.isNull && !$0.isEmpty }
      return clipped ?? CGRect(x: visible.midX, y: visible.midY, width: 1, height: 1)
    }

    /// Selection anchor in `translationAnchorView`, in SwiftUI's top-left origin
    /// so `.translationPresentation` points at the selected text.
    private func selectionAnchorInRootView() -> CGRect? {
      guard let rootView = translationAnchorView else { return nil }
      var rect = convert(selectionAnchorRect(), to: rootView)
      if !rootView.isFlipped {
        rect.origin.y = rootView.bounds.height - rect.maxY
      }
      return rect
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
      case #selector(copy(_:)), #selector(shareSelection(_:)), #selector(lookUpSelection(_:)),
        #selector(startSpeaking(_:)):
        return selectionController.selectedPlainText != nil
      case #selector(translateSelection(_:)):
        return supportsTranslation && selectionController.selectedPlainText != nil
      case #selector(stopSpeaking(_:)):
        return isSpeakingSelection
      case #selector(selectAll(_:)):
        return true
      default:
        return true
      }
    }

    // MARK: - Services

    override func validRequestor(
      forSendType sendType: NSPasteboard.PasteboardType?,
      returnType: NSPasteboard.PasteboardType?
    ) -> Any? {
      if returnType == nil, sendType == .string, selectionController.selectedPlainText != nil {
        return self
      }
      return super.validRequestor(forSendType: sendType, returnType: returnType)
    }

    func writeSelection(to pboard: NSPasteboard, types: [NSPasteboard.PasteboardType]) -> Bool {
      guard types.contains(.string), let text = selectionController.selectedPlainText else { return false }
      pboard.declareTypes([.string], owner: nil)
      return pboard.setString(text, forType: .string)
    }
  }
#endif
