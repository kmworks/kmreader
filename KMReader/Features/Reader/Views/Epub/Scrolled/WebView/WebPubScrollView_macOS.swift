#if os(macOS)
  import WebKit

  /// AppKit identifies the start of a wheel gesture separately from its momentum.
  /// Only a matching document measurement may report that gesture's landing.
  final class WebPubScrollView: EpubWebView {
    private var wheel = ReaderWheelInput()

    override func scrollWheel(with event: NSEvent) {
      wheel.receive(event)
      if let input = wheel.action, event.scrollingDeltaX != 0 || event.scrollingDeltaY != 0 {
        scrollWheel(input, deltaX: -event.scrollingDeltaX, deltaY: -event.scrollingDeltaY)
      }
      super.scrollWheel(with: event)
    }
  }
#endif
