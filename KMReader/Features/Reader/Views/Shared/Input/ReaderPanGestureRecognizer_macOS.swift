#if os(macOS)
  import AppKit

  final class ReaderPanGestureRecognizer: NSPanGestureRecognizer {
    private(set) var input: ReaderNavigationAction?

    override func mouseDown(with event: NSEvent) {
      input = ReaderNavigationAction()
      super.mouseDown(with: event)
    }

    override func reset() {
      input = nil
      super.reset()
    }
  }
#endif
