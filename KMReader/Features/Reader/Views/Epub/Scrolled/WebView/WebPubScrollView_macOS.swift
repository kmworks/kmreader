#if os(macOS)
  import WebKit

  /// AppKit identifies the start of a wheel gesture separately from its momentum.
  /// Only a matching document measurement may report that gesture's landing.
  final class WebPubScrollView: WKWebView {
    private(set) var scrollInput: ReaderNavigationAction?

    override func scrollWheel(with event: NSEvent) {
      if event.phase.contains(.began) || (event.phase.isEmpty && event.momentumPhase.isEmpty) {
        let input = ReaderNavigationAction()
        scrollInput = input
        evaluateJavaScript("window.__kmreaderBeginScrollInput?.('\(input.id.uuidString)')", completionHandler: nil)
      }
      super.scrollWheel(with: event)
    }
  }
#endif
