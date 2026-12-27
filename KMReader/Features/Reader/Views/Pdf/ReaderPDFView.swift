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

    // PDFKit reports intermediate pages during both navigation and zoom.
    // Only page commands can replace a still-visible logical destination.
    override func perform(_ action: PDFAction) {
      guard let coordinator, case .displaying(let anchor) = coordinator.positioning else {
        super.perform(action)
        return
      }
      let origin = origin(for: action)
      let navigation = PdfPagePositioning.isNavigation(action)
      coordinator.positioning = .applying
      super.perform(action)
      if navigation {
        let page = (action as? PDFActionGoTo)?.destination.page
        let target = page.flatMap { document?.index(for: $0) }.flatMap { $0 == NSNotFound ? nil : $0 + 1 }
        coordinator.land(in: self, target: target, origin: origin)
      } else {
        coordinator.positioning = .displaying(anchor: anchor)
        coordinator.notifyPositionedPage(from: self, origin: .presentation)
      }
    }

    #if os(iOS)
      override func didMoveToWindow() {
        super.didMoveToWindow()
        pointer = nil
      }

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
