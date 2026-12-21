#if os(macOS)
  import AppKit
  import YueduCoreText

  /// Mouse-driven text selection for the macOS CoreText EPUB surfaces.
  /// Selection offsets are UTF-16 indices into the chapter's `sourceText`,
  /// shared by paged and continuous display lists.
  @MainActor
  final class CoreTextTextSelectionController {
    private enum DragUnit {
      case character
      case word
      case paragraph
    }

    private static let dragThreshold: CGFloat = 3

    private var displayList: DisplayList?
    private var sourceText = ""
    private var wordTokenizer: CFStringTokenizer?

    private var mouseDownPoint: CGPoint?
    private var anchorRange: NSRange?
    private var dragUnit: DragUnit = .character
    private var isDragging = false

    /// Window whose keyboard handler should yield while this selection is active.
    weak var notificationWindow: NSWindow?

    private(set) var selectedRange: NSRange? {
      didSet {
        let hadSelection = oldValue != nil
        let hasSelection = selectedRange != nil
        if !hadSelection, hasSelection {
          NotificationCenter.default.post(name: .readerTextSelectionDidBegin, object: notificationWindow)
        } else if hadSelection, !hasSelection {
          NotificationCenter.default.post(name: .readerTextSelectionDidDismiss, object: notificationWindow)
        }
      }
    }

    /// Called when the selection range changes so the surface can redraw.
    var onSelectionChange: ((NSRange?) -> Void)?
    /// Called when a selection becomes active (to claim first responder) or clears.
    var onActiveChange: ((Bool) -> Void)?

    var hasSelection: Bool { selectedRange != nil }

    func bind(displayList: DisplayList, sourceText: String) {
      self.displayList = displayList
      if self.sourceText != sourceText {
        self.sourceText = sourceText
        wordTokenizer = nil
        if let range = selectedRange, NSMaxRange(range) > (sourceText as NSString).length {
          clearSelection()
        }
      }
    }

    func clearSelection() {
      mouseDownPoint = nil
      anchorRange = nil
      isDragging = false
      guard selectedRange != nil else { return }
      selectedRange = nil
      onSelectionChange?(nil)
      onActiveChange?(false)
    }

    /// Begins tracking a possible selection. Returns `true` when the mouse-down
    /// landed on text (or extends an existing selection).
    func handleMouseDown(at point: CGPoint, clickCount: Int, extending: Bool) -> Bool {
      mouseDownPoint = point
      isDragging = false

      if clickCount >= 3 {
        guard let hit = characterRange(at: point, nearest: false) else { return false }
        let paragraph = paragraphRange(for: hit)
        dragUnit = .paragraph
        anchorRange = paragraph
        isDragging = true
        apply(paragraph)
        return true
      }
      if clickCount == 2 {
        guard let word = wordRange(at: point) else { return false }
        dragUnit = .word
        anchorRange = word
        isDragging = true
        apply(word)
        return true
      }

      dragUnit = .character
      if extending, let current = selectedRange,
        let focus = characterRange(at: point, nearest: true)
      {
        // Shift-click extends from the existing anchor edge.
        let distanceToStart = abs(focus.location - current.location)
        let distanceToEnd = abs(focus.location - NSMaxRange(current))
        anchorRange =
          distanceToStart < distanceToEnd
          ? NSRange(location: NSMaxRange(current) - 1, length: 1)
          : NSRange(location: current.location, length: 1)
        isDragging = true
        updateSelection(to: focus)
        return true
      }

      guard let hit = characterRange(at: point, nearest: false) else {
        anchorRange = nil
        return false
      }
      anchorRange = hit
      return true
    }

    func handleMouseDragged(at point: CGPoint) -> Bool {
      guard let downPoint = mouseDownPoint, anchorRange != nil else { return false }
      if !isDragging {
        guard hypot(point.x - downPoint.x, point.y - downPoint.y) >= Self.dragThreshold else { return true }
        isDragging = true
      }
      guard let focus = characterRange(at: point, nearest: true) else { return true }
      updateSelection(to: focus)
      return true
    }

    /// Ends tracking. Returns `true` when the gesture was a selection (drag or
    /// multi-click) and the click should not be treated as a page tap.
    func handleMouseUp(at point: CGPoint) -> Bool {
      let wasDragging = isDragging
      mouseDownPoint = nil
      isDragging = false
      anchorRange = nil
      return wasDragging
    }

    // MARK: - Actions

    var selectedPlainText: String? {
      guard let range = selectedRange else { return nil }
      let nsText = sourceText as NSString
      guard range.location < nsText.length, NSMaxRange(range) <= nsText.length else { return nil }
      let raw = nsText.substring(with: range).replacingOccurrences(of: "\u{FFFC}", with: "")
      guard !raw.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
      return raw
    }

    func copySelection() {
      guard let text = selectedPlainText else { return }
      let pasteboard = NSPasteboard.general
      pasteboard.clearContents()
      pasteboard.setString(text, forType: .string)
    }

    func selectAll() {
      let length = (sourceText as NSString).length
      guard length > 0 else { return }
      apply(NSRange(location: 0, length: length))
    }

    func selectionMenu(in view: CoreTextSurfaceView_macOS) -> NSMenu? {
      let menu = NSMenu()
      func addItem(_ title: String, action: Selector) {
        let item = NSMenuItem(title: title, action: action, keyEquivalent: "")
        item.target = view
        menu.addItem(item)
      }
      guard selectedPlainText != nil else {
        // Keep a route to stop speech after the selection has been cleared.
        guard view.isSpeakingSelection else { return nil }
        addItem(String(localized: "Stop Speaking"), action: #selector(CoreTextSurfaceView_macOS.stopSpeaking(_:)))
        return menu
      }
      addItem(String(localized: "Look Up"), action: #selector(CoreTextSurfaceView_macOS.lookUpSelection(_:)))
      if view.supportsTranslation {
        addItem(String(localized: "Translate"), action: #selector(CoreTextSurfaceView_macOS.translateSelection(_:)))
      }
      menu.addItem(.separator())
      addItem(String(localized: "Copy"), action: #selector(CoreTextSurfaceView_macOS.copy(_:)))
      addItem(String(localized: "Share"), action: #selector(CoreTextSurfaceView_macOS.shareSelection(_:)))
      menu.addItem(.separator())
      addItem(String(localized: "Speak"), action: #selector(CoreTextSurfaceView_macOS.startSpeaking(_:)))
      if view.isSpeakingSelection {
        addItem(String(localized: "Stop Speaking"), action: #selector(CoreTextSurfaceView_macOS.stopSpeaking(_:)))
      }
      menu.addItem(.separator())
      addItem(String(localized: "Select All"), action: #selector(CoreTextSurfaceView_macOS.selectAll(_:)))
      return menu
    }

    /// Font and baseline origin (in view coordinates) for the Look Up overlay:
    /// x comes from `anchorRect` (runs can start before the selection) and y from
    /// the horizontal run on that line. Returns `nil` for vertical writing.
    func lookupStyle(
      for range: NSRange,
      anchorRect: CGRect,
      offset: CGPoint
    ) -> (font: NSFont, baselineOrigin: CGPoint)? {
      guard let displayList else { return nil }
      var firstMatch: (font: NSFont, baselineOrigin: CGPoint)?
      for case .text(let item) in displayList.items
      where item.writingMode == .horizontal && NSIntersectionRange(item.sourceRange, range).length > 0 {
        // For horizontal text, `baselineY` is measured downward from the line top.
        let match = (item.font, CGPoint(x: anchorRect.minX, y: item.baselineY + offset.y))
        if item.rect.rawValue.offsetBy(dx: offset.x, dy: offset.y).intersects(anchorRect) {
          return match
        }
        if firstMatch == nil { firstMatch = match }
      }
      return firstMatch
    }

    func selectionRects() -> [CGRect] {
      guard let displayList, let selectedRange else { return [] }
      return displayList.selectionRects(for: selectedRange)
    }

    /// Whether `point` lands on selectable text (used to delay tap zones for double-click).
    func isText(at point: CGPoint) -> Bool {
      wordRange(at: point) != nil
    }

    /// Updates the selection while the view autoscrolls during a drag.
    func updateDragAfterAutoscroll(to point: CGPoint) {
      guard isDragging, let focus = characterRange(at: point, nearest: true) else { return }
      updateSelection(to: focus)
    }

    // MARK: - Geometry & ranges

    private func apply(_ range: NSRange) {
      let length = (sourceText as NSString).length
      let clamped = NSIntersectionRange(range, NSRange(location: 0, length: length))
      guard clamped.length > 0 else { return }
      let wasActive = hasSelection
      if selectedRange != clamped {
        selectedRange = clamped
        onSelectionChange?(clamped)
      }
      if !wasActive { onActiveChange?(true) }
    }

    private func updateSelection(to focus: NSRange) {
      guard let anchor = anchorRange else { return }
      let focusUnit = unitRange(for: focus)
      let start = min(anchor.location, focusUnit.location)
      let end = max(NSMaxRange(anchor), NSMaxRange(focusUnit))
      guard end > start else { return }
      apply(NSRange(location: start, length: end - start))
    }

    private func unitRange(for range: NSRange) -> NSRange {
      switch dragUnit {
      case .character: return range
      case .word: return wordRange(containing: range.location) ?? range
      case .paragraph: return paragraphRange(for: range)
      }
    }

    private func characterRange(at point: CGPoint, nearest: Bool) -> NSRange? {
      guard let displayList, !sourceText.isEmpty else { return nil }
      let nsText = sourceText as NSString
      guard let range = BrowserTextGeometry.range(at: point, in: displayList, source: nsText, nearest: nearest),
        range.location < nsText.length
      else { return nil }
      return range
    }

    private func wordRange(at point: CGPoint) -> NSRange? {
      guard let hit = characterRange(at: point, nearest: false) else { return nil }
      return wordRange(containing: hit.location) ?? hit
    }

    private func wordRange(containing index: Int) -> NSRange? {
      let nsText = sourceText as NSString
      guard index >= 0, index < nsText.length else { return nil }
      if let scalar = Unicode.Scalar(nsText.character(at: index)) {
        if scalar == "\u{FFFC}" || scalar == "\n" || scalar == "\r" || CharacterSet.whitespaces.contains(scalar) {
          return nil
        }
      }
      if wordTokenizer == nil {
        wordTokenizer = CFStringTokenizerCreate(
          nil, sourceText as CFString, CFRange(location: 0, length: nsText.length),
          kCFStringTokenizerUnitWordBoundary, nil)
      }
      guard let wordTokenizer, CFStringTokenizerGoToTokenAtIndex(wordTokenizer, index).rawValue != 0 else {
        return nil
      }
      let range = CFStringTokenizerGetCurrentTokenRange(wordTokenizer)
      guard range.location != kCFNotFound, range.length > 0 else { return nil }
      let token = NSRange(location: range.location, length: range.length)
      let paragraph = nsText.paragraphRange(for: token)
      let clamped = NSIntersectionRange(token, paragraph)
      return clamped.length > 0 ? clamped : token
    }

    private func paragraphRange(for range: NSRange) -> NSRange {
      (sourceText as NSString).paragraphRange(for: range)
    }
  }
#endif
