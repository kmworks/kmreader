#if os(iOS) || os(macOS)
  import PDFKit

  final class ReaderPDFView: PDFView {
    weak var coordinator: PdfDocumentView.Coordinator?

    // PDFKit handles internal links and named page actions outside the scroll
    // lifecycle. Coalesce their synchronous page notifications into one landing.
    override func perform(_ action: PDFAction) {
      guard let coordinator, case .idle = coordinator.positioning,
        action is PDFActionGoTo || action is PDFActionNamed
      else {
        super.perform(action)
        return
      }
      let input = ReaderNavigationAction()
      coordinator.positioning = .applying
      super.perform(action)
      coordinator.positioning = .idle
      coordinator.notifyPositionedPage(from: self, origin: .navigation(input))
    }

    #if os(iOS)
      override func layoutSubviews() {
        super.layoutSubviews()
        coordinator?.position(in: self)
      }
    #else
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
