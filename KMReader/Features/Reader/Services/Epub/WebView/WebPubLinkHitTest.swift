#if os(iOS)
  import WebKit

  @MainActor
  final class WebPubLinkHitTest {
    private weak var webView: WKWebView?
    private weak var window: UIWindow?
    private let url: URL?
    private var isLink: Bool?
    private var action: (() -> Void)?

    init(webView: WKWebView, point: CGPoint) {
      self.webView = webView
      window = webView.window
      url = webView.url
      // Submit before WebKit activates the link. The reply owns the probe
      // through recognizer reset, but only a recognized tap supplies an action.
      webView.callAsyncJavaScript(
        """
        \(WebPubLinkScript.resolver)
        const viewport = window.visualViewport;
        const clientX = viewport ? viewport.offsetLeft + x * viewport.width / width : x;
        const clientY = viewport ? viewport.offsetTop + y * viewport.height / height : y;
        const element = document.elementFromPoint(clientX, clientY);
        return publicationLink(element) !== null;
        """,
        arguments: ["x": point.x, "y": point.y, "width": webView.bounds.width, "height": webView.bounds.height],
        in: nil,
        in: .defaultClient
      ) { result in
        switch result {
        case .success(let value):
          self.isLink = value as? Bool ?? true
        case .failure(let error):
          AppLogger(.reader).error("EPUB link hit test failed: \(error.localizedDescription)")
          self.isLink = true
        }
        self.completeIfReady()
      }
    }

    func performIfNotLink(_ action: @escaping () -> Void) {
      self.action = action
      completeIfReady()
    }

    private func completeIfReady() {
      guard let isLink, let action else { return }
      self.action = nil
      guard !isLink, let webView, let window, webView.window === window, webView.url == url else { return }
      action()
    }
  }
#endif
