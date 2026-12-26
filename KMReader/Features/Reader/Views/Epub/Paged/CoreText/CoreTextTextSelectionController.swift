#if os(iOS)
  import AVFoundation
  import UIKit
  import YueduCoreText

  /// Owns long-press word selection, draggable handles, and the system edit menu
  /// for a CoreText EPUB surface. Selection offsets are UTF-16 indices into the
  /// chapter's `sourceText`, shared by paged and continuous display lists.
  @MainActor
  final class CoreTextTextSelectionController: NSObject, UIEditMenuInteractionDelegate {
    private static let menuIdentifier = "epub.coretext.selection"
    private static let autoScrollEdgeInset: CGFloat = 56
    private static let autoScrollMaxSpeed: CGFloat = 480

    private let selection = TextSelectionManager()
    private weak var contentView: CoreTextSelectableView?
    private weak var scrollView: UIScrollView?
    private var displayList: DisplayList?
    private var sourceText = ""
    private var wordTokenizer: CFStringTokenizer?

    private let startHandle = CoreTextSelectionHandleView(edge: .start)
    private let endHandle = CoreTextSelectionHandleView(edge: .end)
    private var editMenuInteraction: UIEditMenuInteraction?

    private var longPressAnchorWord: NSRange?
    private var dragFixedBoundary: Int?
    private var dragMovingBoundary: Int?
    private var lastDragWord: NSRange?
    private var keepsSelectionOnMenuDismiss = false
    private var didPostSelectionBegin = false
    /// Captured when selection begins: by dismissal the view may already have
    /// left its window, and only the originating window should be notified.
    private weak var notificationWindow: UIWindow?
    private var isClearingSelection = false
    private var isMenuPresented = false
    private var touchOnHandle = false
    private var touchBeganWithSelection = false
    private var pendingMenuSourcePoint: CGPoint?
    private var lastMenuSourcePoint: CGPoint?

    private var autoScrollDisplayLink: CADisplayLink?
    private var autoScrollVelocity = CGPoint.zero
    private var activeTouchInWindow: CGPoint?

    /// Presents the system translation popover for the current selection (iOS 17.4+).
    weak var translationPresenter: CoreTextTranslationPresenter?
    /// View whose coordinate space hosts `.translationPresentation` (the host controller's view).
    weak var translationAnchorView: UIView?
    /// BCP-47 publication language used to pick the speech voice when available.
    var speechLanguage: String?
    /// Created on first Speak; runs in its own system-managed audio session so
    /// silent mode, other apps' audio, and volume-button capture are unaffected.
    private var speechSynthesizer: AVSpeechSynthesizer?

    /// Notifies the host when a selection becomes active or is cleared.
    var onActiveChange: ((Bool) -> Void)?
    /// Notifies the host when a long-press or handle-drag selection gesture ends.
    var onGestureEnd: (() -> Void)?

    var hasSelection: Bool {
      selection.hasSelection
    }

    var isLongPressSelecting: Bool {
      longPressAnchorWord != nil
    }

    var isGestureActive: Bool {
      isLongPressSelecting || dragFixedBoundary != nil
    }

    var handlePanRecognizers: [UIPanGestureRecognizer] {
      [startHandle.panRecognizer, endHandle.panRecognizer]
    }

    override init() {
      super.init()
      startHandle.onPan = { [weak self] recognizer in
        self?.handleHandlePan(recognizer, edge: .start)
      }
      endHandle.onPan = { [weak self] recognizer in
        self?.handleHandlePan(recognizer, edge: .end)
      }
    }

    /// Attaches selection chrome to the visible surface. Rebinding to the same
    /// surface only refreshes geometry; moving to another surface migrates the
    /// handles and edit-menu interaction.
    func bind(
      contentView: CoreTextSelectableView,
      displayList: DisplayList,
      sourceText: String,
      scrollView: UIScrollView? = nil
    ) {
      if self.contentView !== contentView {
        tearDownInteraction()
        self.contentView = contentView
        contentView.selectionController = self
        contentView.addSubview(startHandle)
        contentView.addSubview(endHandle)
        let interaction = UIEditMenuInteraction(delegate: self)
        contentView.addInteraction(interaction)
        editMenuInteraction = interaction
      }
      self.scrollView = scrollView
      self.displayList = displayList
      if self.sourceText != sourceText {
        self.sourceText = sourceText
        wordTokenizer = nil
      }
      refresh()
    }

    func canBeginSelection(at point: CGPoint) -> Bool {
      guard !isGestureActive, !isHandlePoint(point) else { return false }
      return wordRange(at: point, nearest: false, skippingWhitespace: false) != nil
    }

    /// Records at touch-down (before scroll-view touch delaying) whether the
    /// touch landed on a selection handle, so menu dismissal keeps the selection.
    func noteTouchBegan(at point: CGPoint) {
      touchOnHandle = hasSelection && isHandlePoint(point)
      touchBeganWithSelection = hasSelection && !touchOnHandle
    }

    @discardableResult
    func beginSelection(at point: CGPoint) -> Bool {
      guard !isHandlePoint(point),
        let word = wordRange(at: point, nearest: false, skippingWhitespace: false)
      else {
        return false
      }
      if !hasSelection {
        postSelectionDidBeginIfNeeded()
      }
      HapticFeedback.light()
      longPressAnchorWord = word
      dragFixedBoundary = nil
      dragMovingBoundary = nil
      lastDragWord = word
      apply(range: word)
      contentView?.becomeFirstResponder()
      onActiveChange?(true)
      presentMenu(at: point)
      return true
    }

    func updateLongPressSelection(at point: CGPoint) {
      guard let anchorWord = longPressAnchorWord else { return }
      activeTouchInWindow = contentView.flatMap { $0.convert(point, to: $0.window) }
      updateAutoScroll()
      guard
        let hovered = wordRange(at: point, nearest: true, skippingWhitespace: true)
      else { return }
      updateDragWord(hovered)
      let range: NSRange
      if hovered.location >= NSMaxRange(anchorWord) {
        range = NSRange(location: anchorWord.location, length: NSMaxRange(hovered) - anchorWord.location)
      } else if NSMaxRange(hovered) <= anchorWord.location {
        range = NSRange(location: hovered.location, length: NSMaxRange(anchorWord) - hovered.location)
      } else {
        range = anchorWord
      }
      apply(range: range)
    }

    func endLongPressSelection() {
      guard longPressAnchorWord != nil else { return }
      longPressAnchorWord = nil
      activeTouchInWindow = nil
      stopAutoScroll()
      if hasSelection, let contentView {
        presentMenu(at: endHandleCenter(in: contentView))
      }
      onGestureEnd?()
    }

    /// Consumes taps while a selection is active so dismissing the selection
    /// never turns the page or follows a link underneath.
    func handleTap(at point: CGPoint) -> Bool {
      // The edit menu clears the selection on touch-down; still consume the tap.
      let hadSelection = hasSelection || touchBeganWithSelection
      touchBeganWithSelection = false
      guard hadSelection else { return false }
      if hasSelection, isHandlePoint(point) { return true }
      if hasSelection, visibleSelectionRects().contains(where: { $0.insetBy(dx: -4, dy: -4).contains(point) }) {
        presentMenu(at: point)
      } else {
        clearSelection()
      }
      return true
    }

    func clearSelection() {
      guard !isClearingSelection else { return }
      isClearingSelection = true
      defer { isClearingSelection = false }
      let hadSelection = hasSelection || isGestureActive
      longPressAnchorWord = nil
      dragFixedBoundary = nil
      dragMovingBoundary = nil
      lastDragWord = nil
      activeTouchInWindow = nil
      touchOnHandle = false
      pendingMenuSourcePoint = nil
      keepsSelectionOnMenuDismiss = false
      stopAutoScroll()
      // Speech and translation are tied to this surface's active selection so
      // neither outlives a reflow, page turn, or dismissal; neighbour pages in
      // Cover/Curl clearing an empty selection must not dismiss them.
      if hadSelection {
        if speechSynthesizer?.isSpeaking == true {
          speechSynthesizer?.stopSpeaking(at: .immediate)
        }
        translationPresenter?.dismiss()
      }
      selection.clear()
      dismissMenu()
      startHandle.isHidden = true
      endHandle.isHidden = true
      contentView?.selectionRange = nil
      if contentView?.isFirstResponder == true {
        contentView?.resignFirstResponder()
      }
      if didPostSelectionBegin {
        didPostSelectionBegin = false
        NotificationCenter.default.post(name: .readerTextSelectionDidDismiss, object: notificationWindow)
        notificationWindow = nil
      }
      if hadSelection {
        onActiveChange?(false)
      }
    }

    func visibleRectDidChange() {
      guard hasSelection, !isGestureActive else { return }
      editMenuInteraction?.updateVisibleMenuPosition(animated: false)
    }

    // MARK: - Standard edit actions

    func canPerformSelectionAction(_ action: Selector) -> Bool {
      switch action {
      case #selector(UIResponder.copy(_:)):
        return selectedPlainText != nil
      case #selector(UIResponder.selectAll(_:)):
        let length = (sourceText as NSString).length
        guard length > 0 else { return false }
        return selection.selectedRange != NSRange(location: 0, length: length)
      case #selector(CoreTextSelectableView.share(_:)), #selector(CoreTextSelectableView.lookup(_:)):
        return selectedPlainText != nil
      default:
        return false
      }
    }

    func copySelection() {
      guard let text = selectedPlainText else { return }
      UIPasteboard.general.string = text
      clearSelection()
    }

    func selectAll() {
      let length = (sourceText as NSString).length
      guard length > 0, let contentView else { return }
      if !hasSelection {
        postSelectionDidBeginIfNeeded()
      }
      longPressAnchorWord = nil
      dragFixedBoundary = nil
      dragMovingBoundary = nil
      apply(range: NSRange(location: 0, length: length))
      contentView.becomeFirstResponder()
      onActiveChange?(true)
      let visible = visibleContentRect
      let center = CGPoint(x: visible.midX, y: visible.midY)
      if isMenuPresented {
        // UIKit dismisses the menu after the action returns; reopen it for the full selection.
        pendingMenuSourcePoint = center
      } else {
        presentMenu(at: center)
      }
    }

    func shareSelection() {
      guard let text = selectedPlainText else { return }
      dismissMenuKeepingSelection()
      ShareHelper.share(items: [text])
    }

    private var lookupTerm: String? {
      guard let term = selectedPlainText?.trimmingCharacters(in: .whitespacesAndNewlines),
        !term.isEmpty,
        term.count <= 64,
        !term.contains(where: \.isNewline),
        UIReferenceLibraryViewController.dictionaryHasDefinition(forTerm: term)
      else { return nil }
      return term
    }

    func lookUpSelection() {
      guard let term = lookupTerm, let presenter = topPresenter() else { return }
      dismissMenuKeepingSelection()
      presenter.present(UIReferenceLibraryViewController(term: term), animated: true)
    }

    func translateSelection() {
      guard let text = selectedPlainText, let contentView, let anchorView = translationAnchorView else { return }
      let rects = visibleSelectionRects()
      // Anchor to the line the menu was invoked from rather than the whole selection.
      let target =
        lastMenuSourcePoint.flatMap { point in rects.first { $0.insetBy(dx: -4, dy: -4).contains(point) } }
        ?? rects.first
      let anchor =
        target.map { contentView.convert($0, to: anchorView) }
        ?? CGRect(x: anchorView.bounds.midX, y: anchorView.bounds.midY, width: 1, height: 1)
      dismissMenuKeepingSelection()
      translationPresenter?.present(text, anchor: anchor)
    }

    func speakSelection() {
      guard let text = selectedPlainText else { return }
      dismissMenuKeepingSelection()
      let synthesizer = ensureSpeechSynthesizer()
      synthesizer.stopSpeaking(at: .immediate)
      let utterance = AVSpeechUtterance(string: text)
      utterance.voice = CoreTextSpeechVoice.voice(for: text, publicationLanguage: speechLanguage)
      synthesizer.speak(utterance)
    }

    func stopSpeaking() {
      speechSynthesizer?.stopSpeaking(at: .immediate)
      dismissMenuKeepingSelection()
    }

    private func ensureSpeechSynthesizer() -> AVSpeechSynthesizer {
      if let speechSynthesizer { return speechSynthesizer }
      let synthesizer = AVSpeechSynthesizer()
      synthesizer.usesApplicationAudioSession = false
      speechSynthesizer = synthesizer
      return synthesizer
    }

    // MARK: - UIEditMenuInteractionDelegate

    func editMenuInteraction(
      _ interaction: UIEditMenuInteraction,
      menuFor configuration: UIEditMenuConfiguration,
      suggestedActions: [UIMenuElement]
    ) -> UIMenu? {
      lastMenuSourcePoint = configuration.sourcePoint
      var actions = suggestedActions
      var insertionIndex = min(1, actions.count)
      if lookupTerm != nil {
        actions.insert(
          UIAction(
            title: String(localized: "Look Up"),
            image: UIImage(systemName: AppIcon.search)
          ) { [weak self] _ in
            self?.lookUpSelection()
          },
          at: insertionIndex
        )
        insertionIndex += 1
      }
      if translationPresenter != nil {
        actions.insert(
          UIAction(
            title: String(localized: "Translate"),
            image: UIImage(systemName: AppIcon.translate)
          ) { [weak self] _ in
            self?.translateSelection()
          },
          at: insertionIndex
        )
      }
      actions.append(
        UIAction(
          title: String(localized: "Speak"),
          image: UIImage(systemName: AppIcon.speak)
        ) { [weak self] _ in
          self?.speakSelection()
        }
      )
      if speechSynthesizer?.isSpeaking == true {
        actions.append(
          UIAction(
            title: String(localized: "Stop Speaking"),
            image: UIImage(systemName: AppIcon.stopSpeaking)
          ) { [weak self] _ in
            self?.stopSpeaking()
          }
        )
      }
      return UIMenu(children: actions)
    }

    func editMenuInteraction(
      _ interaction: UIEditMenuInteraction,
      targetRectFor configuration: UIEditMenuConfiguration
    ) -> CGRect {
      let rects = visibleSelectionRects()
      if let hit = rects.first(where: { $0.contains(configuration.sourcePoint) }) {
        return hit
      }
      guard !rects.isEmpty else { return .null }
      return rects.dropFirst().reduce(rects[0]) { $0.union($1) }
    }

    func editMenuInteraction(
      _ interaction: UIEditMenuInteraction,
      willDismissMenuFor configuration: UIEditMenuConfiguration,
      animator: UIEditMenuInteractionAnimating
    ) {
      isMenuPresented = false
      if let reopenPoint = pendingMenuSourcePoint {
        pendingMenuSourcePoint = nil
        keepsSelectionOnMenuDismiss = false
        animator.addCompletion { [weak self] in
          self?.presentMenu(at: reopenPoint)
        }
        return
      }
      let keepsSelection = keepsSelectionOnMenuDismiss
      keepsSelectionOnMenuDismiss = false
      // The edit menu dismisses on touch-down before a handle's pan recognizer
      // crosses its movement threshold; keep the selection for that drag.
      guard !isClearingSelection, !keepsSelection, !isGestureActive, !touchOnHandle else {
        return
      }
      clearSelection()
    }

    // MARK: - Handle dragging

    /// Resolves a point in `contentView` coordinates to a visible selection
    /// handle, including handle geometry that overflows `contentView.bounds`.
    /// When padded hit areas overlap on a narrow selection, the handle whose
    /// visible dot or stem is closer wins.
    func handle(at point: CGPoint) -> CoreTextSelectionHandleView? {
      let candidates = [startHandle, endHandle].filter { !$0.isHidden && $0.frame.contains(point) }
      guard candidates.count > 1 else { return candidates.first }
      return candidates.min { $0.visualDistance(to: point) < $1.visualDistance(to: point) }
    }

    private func isHandlePoint(_ point: CGPoint) -> Bool {
      handle(at: point) != nil
    }

    private func handleHandlePan(_ recognizer: UIPanGestureRecognizer, edge: CoreTextSelectionHandleView.Edge) {
      guard let contentView else { return }
      let point = recognizer.location(in: contentView)
      switch recognizer.state {
      case .began:
        guard let current = selection.selectedRange else { return }
        HapticFeedback.prepare()
        dragFixedBoundary = edge == .start ? NSMaxRange(current) : current.location
        dragMovingBoundary = edge == .start ? current.location : NSMaxRange(current)
        lastDragWord = nil
        dismissMenuKeepingSelection()
        activeTouchInWindow = contentView.convert(point, to: contentView.window)
      case .changed:
        guard let fixed = dragFixedBoundary else { return }
        activeTouchInWindow = contentView.convert(point, to: contentView.window)
        updateHandleDrag(at: point, fixedBoundary: fixed)
        updateAutoScroll()
      case .ended, .cancelled, .failed:
        dragFixedBoundary = nil
        dragMovingBoundary = nil
        lastDragWord = nil
        activeTouchInWindow = nil
        stopAutoScroll()
        if hasSelection {
          presentMenu(at: edge == .start ? startHandleCenter(in: contentView) : endHandleCenter(in: contentView))
        }
        onGestureEnd?()
      default:
        break
      }
    }

    private func updateHandleDrag(at point: CGPoint, fixedBoundary: Int) {
      guard
        let hovered = wordRange(at: point, nearest: true, skippingWhitespace: true)
      else { return }
      updateDragWord(hovered)
      let moving: Int
      if hovered.location >= fixedBoundary {
        moving = NSMaxRange(hovered)
      } else if NSMaxRange(hovered) <= fixedBoundary {
        moving = hovered.location
      } else {
        moving = (dragMovingBoundary ?? fixedBoundary) <= fixedBoundary ? hovered.location : NSMaxRange(hovered)
      }
      dragMovingBoundary = moving
      let start = min(fixedBoundary, moving)
      let end = max(fixedBoundary, moving)
      guard end > start else { return }
      apply(range: NSRange(location: start, length: end - start))
    }

    private func updateDragWord(_ hovered: NSRange) {
      if hovered != lastDragWord {
        lastDragWord = hovered
        HapticFeedback.selectionChanged()
      }
    }

    // MARK: - Geometry & word resolution

    private func apply(range: NSRange) {
      let length = (sourceText as NSString).length
      guard length > 0 else { return }
      let clamped = NSIntersectionRange(range, NSRange(location: 0, length: length))
      guard clamped.length > 0 else { return }
      selection.setSelection(range: clamped, maxLength: length)
      refresh()
    }

    private func refresh() {
      guard let contentView, let displayList, let range = selection.selectedRange else {
        contentView?.selectionRange = nil
        startHandle.isHidden = true
        endHandle.isHidden = true
        return
      }
      contentView.selectionRange = range
      let isVertical = writingMode(in: displayList) == .verticalRTL
      let bounds = visibleContentRect

      if let caret = BrowserTextGeometry.caret(at: range.location, isEnd: false, in: displayList),
        let span = lineSpan(at: range.location, isVertical: isVertical, in: displayList)
      {
        startHandle.place(caret: caret, lineSpan: span, isVertical: isVertical)
        startHandle.isHidden = !startHandle.frame.intersects(bounds)
      } else {
        startHandle.isHidden = true
      }

      if let end = endHandleGeometry(for: range, isVertical: isVertical, in: displayList) {
        endHandle.place(caret: end.caret, lineSpan: end.span, isVertical: isVertical)
        endHandle.isHidden = !endHandle.frame.intersects(bounds)
      } else {
        endHandle.isHidden = true
      }
      contentView.bringSubviewToFront(startHandle)
      contentView.bringSubviewToFront(endHandle)
      editMenuInteraction?.updateVisibleMenuPosition(animated: false)
    }

    private func endHandleGeometry(
      for range: NSRange, isVertical: Bool, in displayList: DisplayList
    ) -> (caret: CGPoint, span: ClosedRange<CGFloat>)? {
      let endOffset = NSMaxRange(range)
      if let caret = BrowserTextGeometry.caret(at: endOffset, isEnd: true, in: displayList),
        let span = lineSpan(at: endOffset - 1, isVertical: isVertical, in: displayList)
      {
        return (caret, span)
      }
      // Select All can end past trailing whitespace that owns no rendered glyphs.
      guard endOffset == (sourceText as NSString).length,
        let lastOffset = displayList.items.lazy.compactMap({ item -> Int? in
          guard case .text(let text) = item, text.sourceRange.length > 0 else { return nil }
          return NSMaxRange(text.sourceRange)
        }).max(),
        let caret = BrowserTextGeometry.caret(at: lastOffset, isEnd: true, in: displayList),
        let span = lineSpan(at: lastOffset - 1, isVertical: isVertical, in: displayList)
      else { return nil }
      return (caret, span)
    }

    private func lineSpan(at offset: Int, isVertical: Bool, in displayList: DisplayList) -> ClosedRange<CGFloat>? {
      guard let rect = displayList.selectionRects(for: NSRange(location: offset, length: 1)).first else {
        return nil
      }
      return isVertical ? rect.minX...rect.maxX : rect.minY...rect.maxY
    }

    private func writingMode(in displayList: DisplayList) -> ReaderWritingMode {
      for item in displayList.items {
        if case .text(let text) = item {
          return text.writingMode
        }
      }
      return .horizontal
    }

    private func wordRange(at point: CGPoint, nearest: Bool, skippingWhitespace: Bool) -> NSRange? {
      guard let displayList, !sourceText.isEmpty else { return nil }
      let nsText = sourceText as NSString
      guard
        let charRange = BrowserTextGeometry.range(
          at: point, in: displayList, source: nsText, nearest: nearest),
        charRange.location < nsText.length
      else { return nil }

      let scalar = Unicode.Scalar(nsText.character(at: charRange.location))
      let isImage = scalar == "\u{FFFC}"
      let isNewline = scalar == "\n" || scalar == "\r"
      let isSpace = scalar.map { CharacterSet.whitespaces.contains($0) } ?? false
      if isImage || isNewline {
        return charRange
      }
      if isSpace {
        return skippingWhitespace ? nil : charRange
      }

      guard let word = systemWordRange(at: charRange.location, in: nsText) else { return charRange }
      let paragraph = nsText.paragraphRange(for: charRange)
      let clamped = NSIntersectionRange(word, paragraph)
      guard clamped.location != NSNotFound, clamped.length > 0 else { return charRange }
      return clamped
    }

    /// Uses the same word-boundary tokenizer as system double-tap selection.
    private func systemWordRange(at index: Int, in text: NSString) -> NSRange? {
      guard index >= 0, index < text.length else { return nil }
      if wordTokenizer == nil {
        wordTokenizer = CFStringTokenizerCreate(
          nil,
          text,
          CFRange(location: 0, length: text.length),
          kCFStringTokenizerUnitWordBoundary,
          nil
        )
      }
      guard let wordTokenizer,
        CFStringTokenizerGoToTokenAtIndex(wordTokenizer, index).rawValue != 0
      else { return nil }
      let range = CFStringTokenizerGetCurrentTokenRange(wordTokenizer)
      guard range.location != kCFNotFound, range.length > 0 else { return nil }
      return NSRange(location: range.location, length: range.length)
    }

    private var visibleContentRect: CGRect {
      guard let contentView else { return .zero }
      guard let scrollView, scrollView.window != nil else { return contentView.bounds }
      return contentView.convert(scrollView.bounds, from: scrollView)
    }

    private func visibleSelectionRects() -> [CGRect] {
      guard let displayList, let range = selection.selectedRange else { return [] }
      let bounds = visibleContentRect
      return displayList.selectionRects(for: range).filter { $0.intersects(bounds) }
    }

    private var selectedPlainText: String? {
      guard let range = selection.selectedRange else { return nil }
      let nsText = sourceText as NSString
      guard range.location < nsText.length, NSMaxRange(range) <= nsText.length else { return nil }
      let raw = nsText.substring(with: range).replacingOccurrences(of: "\u{FFFC}", with: "")
      guard !raw.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
      return raw
    }

    private func startHandleCenter(in view: UIView) -> CGPoint {
      CGPoint(x: startHandle.frame.midX, y: startHandle.frame.midY)
    }

    private func endHandleCenter(in view: UIView) -> CGPoint {
      CGPoint(x: endHandle.frame.midX, y: endHandle.frame.midY)
    }

    private func presentMenu(at point: CGPoint) {
      guard hasSelection, let editMenuInteraction, !visibleSelectionRects().isEmpty else { return }
      if isMenuPresented {
        editMenuInteraction.updateVisibleMenuPosition(animated: false)
        return
      }
      let configuration = UIEditMenuConfiguration(
        identifier: Self.menuIdentifier, sourcePoint: point)
      keepsSelectionOnMenuDismiss = false
      isMenuPresented = true
      editMenuInteraction.presentEditMenu(with: configuration)
    }

    private func dismissMenu() {
      isMenuPresented = false
      editMenuInteraction?.dismissMenu()
    }

    /// Dismisses the menu while keeping the selection. UIKit delivers
    /// `willDismissMenuFor` asynchronously after the action returns, so the
    /// intent is stored until that callback consumes it.
    private func dismissMenuKeepingSelection() {
      if isMenuPresented {
        keepsSelectionOnMenuDismiss = true
      }
      dismissMenu()
    }

    private func postSelectionDidBeginIfNeeded() {
      guard !didPostSelectionBegin else { return }
      didPostSelectionBegin = true
      notificationWindow = contentView?.window
      NotificationCenter.default.post(name: .readerTextSelectionDidBegin, object: notificationWindow)
    }

    private func tearDownInteraction() {
      stopAutoScroll()
      if hasSelection {
        speechSynthesizer?.stopSpeaking(at: .immediate)
        translationPresenter?.dismiss()
      }
      keepsSelectionOnMenuDismiss = false
      dismissMenu()
      if let contentView, let editMenuInteraction {
        contentView.removeInteraction(editMenuInteraction)
      }
      editMenuInteraction = nil
      startHandle.removeFromSuperview()
      endHandle.removeFromSuperview()
      self.contentView?.selectionController = nil
      self.contentView?.selectionRange = nil
    }

    private func topPresenter() -> UIViewController? {
      guard let scene = contentView?.window?.windowScene else { return nil }
      var top = scene.windows.first(where: \.isKeyWindow)?.rootViewController ?? scene.windows.first?.rootViewController
      while let presented = top?.presentedViewController {
        top = presented
      }
      return top
    }

    // MARK: - Edge auto-scroll (continuous mode)

    private func updateAutoScroll() {
      guard let scrollView, let windowPoint = activeTouchInWindow, scrollView.window != nil else {
        stopAutoScroll()
        return
      }
      let point = scrollView.convert(windowPoint, from: scrollView.window)
      let visible = scrollView.bounds.inset(by: scrollView.adjustedContentInset)
      let edge = Self.autoScrollEdgeInset
      var velocity = CGPoint.zero
      if visible.height > edge * 2 {
        if point.y < visible.minY + edge, scrollView.contentOffset.y > -scrollView.adjustedContentInset.top {
          velocity.y = -Self.autoScrollMaxSpeed * min(1, (visible.minY + edge - point.y) / edge)
        } else if point.y > visible.maxY - edge,
          scrollView.contentOffset.y < scrollView.contentSize.height - scrollView.bounds.height
            + scrollView.adjustedContentInset.bottom
        {
          velocity.y = Self.autoScrollMaxSpeed * min(1, (point.y - (visible.maxY - edge)) / edge)
        }
      }
      if visible.width > edge * 2, scrollView.contentSize.width > scrollView.bounds.width + 1 {
        if point.x < visible.minX + edge, scrollView.contentOffset.x > -scrollView.adjustedContentInset.left {
          velocity.x = -Self.autoScrollMaxSpeed * min(1, (visible.minX + edge - point.x) / edge)
        } else if point.x > visible.maxX - edge,
          scrollView.contentOffset.x < scrollView.contentSize.width - scrollView.bounds.width
            + scrollView.adjustedContentInset.right
        {
          velocity.x = Self.autoScrollMaxSpeed * min(1, (point.x - (visible.maxX - edge)) / edge)
        }
      }
      autoScrollVelocity = velocity
      if velocity == .zero {
        stopAutoScroll()
      } else if autoScrollDisplayLink == nil {
        let link = CADisplayLink(target: self, selector: #selector(stepAutoScroll(_:)))
        link.add(to: .main, forMode: .common)
        autoScrollDisplayLink = link
      }
    }

    @objc private func stepAutoScroll(_ link: CADisplayLink) {
      guard let scrollView, let windowPoint = activeTouchInWindow, isGestureActive else {
        stopAutoScroll()
        return
      }
      let dt = CGFloat(max(0, link.targetTimestamp - link.timestamp))
      let step = CGPoint(x: autoScrollVelocity.x * dt, y: autoScrollVelocity.y * dt)
      let minX = -scrollView.adjustedContentInset.left
      let maxX = max(
        minX, scrollView.contentSize.width - scrollView.bounds.width + scrollView.adjustedContentInset.right)
      let minY = -scrollView.adjustedContentInset.top
      let maxY = max(
        minY, scrollView.contentSize.height - scrollView.bounds.height + scrollView.adjustedContentInset.bottom)
      let next = CGPoint(
        x: min(maxX, max(minX, scrollView.contentOffset.x + step.x)),
        y: min(maxY, max(minY, scrollView.contentOffset.y + step.y))
      )
      guard next != scrollView.contentOffset else {
        stopAutoScroll()
        return
      }
      scrollView.setContentOffset(next, animated: false)
      guard let contentView else { return }
      let point = contentView.convert(windowPoint, from: contentView.window)
      if let fixed = dragFixedBoundary {
        updateHandleDrag(at: point, fixedBoundary: fixed)
      } else if isLongPressSelecting {
        updateLongPressSelection(at: point)
      }
      updateAutoScroll()
    }

    private func stopAutoScroll() {
      autoScrollDisplayLink?.invalidate()
      autoScrollDisplayLink = nil
      autoScrollVelocity = .zero
    }
  }
#endif
