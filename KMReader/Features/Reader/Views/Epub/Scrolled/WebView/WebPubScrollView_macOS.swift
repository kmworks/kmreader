#if os(macOS)
  import WebKit

  /// AppKit identifies the start of a wheel gesture separately from its momentum.
  /// Only a matching document measurement may report that gesture's landing.
  final class WebPubScrollView: EpubWebView {
    private var wheel = ReaderWheelInput()
    override var wheelInput: ReaderNavigationAction? { wheel.action }

    override func scrollWheel(with event: NSEvent) {
      wheel.receive(event)
      if let input = wheel.action, event.scrollingDeltaY != 0 {
        evaluateJavaScript(
          "window.__kmreaderWheelInput?.('\(input.id.uuidString)', \(event.scrollingDeltaY))", completionHandler: nil)
      }
      super.scrollWheel(with: event)
    }
  }
#endif
