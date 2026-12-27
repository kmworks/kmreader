#if os(iOS)
  import UIKit
  import WebKit

  final class WebPubTapGestureRecognizer: UITapGestureRecognizer {
    private var tapInput: ReaderNavigationAction?
    private var linkHitTest: WebPubLinkHitTest?

    /// Reports each touch-down in the recognizer view's coordinates, so hosts can
    /// prefetch hit tests (e.g. page images) before a tap or long-press resolves.
    var onTouchBegan: ((CGPoint) -> Void)?

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent) {
      tapInput = nil
      linkHitTest = nil
      // Only single-touch sequences drive tap zones and image prefetches; a
      // second finger belongs to a pinch/scroll and must not replace the hit.
      if event.allTouches?.count == 1, let touch = touches.first {
        tapInput = ReaderNavigationAction()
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
      super.touchesBegan(touches, with: event)
    }

    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent) {
      tapInput = nil
      linkHitTest = nil
      super.touchesCancelled(touches, with: event)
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
