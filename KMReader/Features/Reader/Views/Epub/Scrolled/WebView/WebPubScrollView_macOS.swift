#if os(macOS)
  import WebKit

  /// AppKit identifies the start of a wheel gesture separately from its momentum.
  /// Only a matching document measurement may report that gesture's landing.
  final class WebPubScrollView: WKWebView {
    private var wheel = ReaderWheelInput()
    var scrollInput: ReaderNavigationAction? { wheel.action }

    override func scrollWheel(with event: NSEvent) {
      let previous = wheel.action
      wheel.receive(event)
      if let input = wheel.action, input != previous {
        evaluateJavaScript("window.__kmreaderBeginScrollInput?.('\(input.id.uuidString)')", completionHandler: nil)
      }
      super.scrollWheel(with: event)
    }
  }
#endif
