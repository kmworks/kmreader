#if os(iOS) || os(macOS)
  import PDFKit

  final class ReaderPDFView: PDFView {
    weak var coordinator: PdfDocumentView.Coordinator?

    private var pointer: (input: ReaderNavigationAction, action: PDFAction?)?

    func beginPointer(_ input: ReaderNavigationAction, at point: CGPoint) {
      let action = page(for: point, nearest: false).flatMap { page in
        page.annotation(at: convert(point, to: page))?.action
      }
      pointer = (input, action)
    }

    func beginDrag() -> PdfPagePositioning.Origin {
      defer { pointer = nil }
      return pointer.map { .navigation($0.input) } ?? .presentation
    }

    private func origin(for action: PDFAction) -> PdfPagePositioning.Origin {
      #if os(macOS)
        if let keyInput { return .navigation(keyInput) }
      #endif
      defer { pointer = nil }
      guard let pointer, pointer.action === action else { return .presentation }
      return .navigation(pointer.input)
    }

    // PDFKit runs named actions and its own keyboard commands through these.
    private var isReversed: Bool { readerDocument?.isReversed == true }

    override func goToNextPage(_ sender: Any?) {
      if isReversed { super.goToPreviousPage(sender) } else { super.goToNextPage(sender) }
    }

    override func goToPreviousPage(_ sender: Any?) {
      if isReversed { super.goToNextPage(sender) } else { super.goToPreviousPage(sender) }
    }

    override func goToFirstPage(_ sender: Any?) {
      if isReversed { super.goToLastPage(sender) } else { super.goToFirstPage(sender) }
    }

    override func goToLastPage(_ sender: Any?) {
      if isReversed { super.goToFirstPage(sender) } else { super.goToLastPage(sender) }
    }

    private func resize(to size: CGSize, apply: () -> Void) {
      if size != bounds.size, !bounds.isEmpty {
        coordinator?.viewportWillResize(in: self)
      }
      apply()
    }

    override func perform(_ action: PDFAction) {
      guard let coordinator else {
        super.perform(action)
        return
      }
      coordinator.perform(action, in: self, origin: origin(for: action)) {
        super.perform(action)
      }
    }

    #if os(iOS)
      // The document fills the reader edge to edge. PDFKit subtracts the safe area when it
      // fits the pages, and on rotation it does so before the new orientation's safe area
      // arrives, which leaves the pages too small.
      override var safeAreaInsets: UIEdgeInsets { .zero }

      override var frame: CGRect {
        get { super.frame }
        set { resize(to: newValue.size) { super.frame = newValue } }
      }

      override var bounds: CGRect {
        get { super.bounds }
        set { resize(to: newValue.size) { super.bounds = newValue } }
      }

      override func didMoveToWindow() {
        super.didMoveToWindow()
        pointer = nil
      }

      override func layoutSubviews() {
        super.layoutSubviews()
        coordinator?.position(in: self)
      }
    #else
      override func setFrameSize(_ newSize: NSSize) {
        resize(to: newSize) { super.setFrameSize(newSize) }
      }

      // PDFKit handles wheels in private subviews and may turn a page without
      // starting a live scroll. Capture the event before AppKit dispatches it.
      private var wheel = ReaderWheelInput()
      private var wheelMonitor: Any?
      private weak var wheelEvent: NSEvent?

      private var keyInput: ReaderNavigationAction?

      override func keyDown(with event: NSEvent) {
        keyInput = ReaderNavigationAction()
        defer { keyInput = nil }
        super.keyDown(with: event)
      }

      var currentEventAction: ReaderNavigationAction? {
        if let keyInput { return keyInput }
        guard let wheelEvent, window?.currentEvent === wheelEvent else { return nil }
        return wheel.action
      }

      override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if let wheelMonitor { NSEvent.removeMonitor(wheelMonitor) }
        pointer = nil
        wheelMonitor = nil
        wheelEvent = nil
        wheel = ReaderWheelInput()
        guard window != nil else { return }
        wheelMonitor = NSEvent.addLocalMonitorForEvents(matching: .scrollWheel) { [weak self] event in
          guard let self, let window, event.window === window,
            bounds.contains(convert(event.locationInWindow, from: nil))
          else { return event }
          wheelEvent = event
          wheel.receive(event)
          return event
        }
      }

      override func layout() {
        super.layout()
        coordinator?.position(in: self)
      }
    #endif
  }
#endif
