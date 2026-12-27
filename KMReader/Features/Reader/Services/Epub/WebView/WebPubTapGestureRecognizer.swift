#if os(iOS)
  import UIKit
  import WebKit

  final class WebPubTapGestureRecognizer: ReaderTapGestureRecognizer {
    private var linkHitTest: WebPubLinkHitTest?

    /// Reports each touch-down in the recognizer view's coordinates, so hosts can
    /// prefetch hit tests (e.g. page images) before a tap or long-press resolves.
    var onTouchBegan: ((CGPoint) -> Void)?

    override func prepareTap(at touch: UITouch) {
      onTouchBegan?(touch.location(in: view))
      var touchedView = touch.view
      while let candidate = touchedView {
        if let webView = candidate as? WKWebView {
          linkHitTest = WebPubLinkHitTest(webView: webView, point: touch.location(in: webView))
          break
        }
        touchedView = candidate.superview
      }
    }

    override func reset() {
      linkHitTest = nil
      super.reset()
    }

    func performIfNotLink(_ action: @escaping (ReaderNavigationAction) -> Void) {
      guard state == .ended, let input = tapInput else { return }
      if let linkHitTest {
        linkHitTest.performIfNotLink { action(input) }
      } else {
        action(input)
      }
    }
  }
#endif
