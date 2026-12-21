#if os(iOS) || os(macOS)
  import WebKit

  /// Drives one `loadHTMLString` at a time on the embed renderer's offscreen
  /// web view. Callbacks are accepted only for the `WKNavigation` this waiter
  /// started; any other navigation (e.g. triggered by embed markup) is cancelled.
  @MainActor
  final class CoreTextEmbedNavigationWaiter: NSObject, WKNavigationDelegate {
    private var continuation: CheckedContinuation<Bool, Never>?
    private var timeoutTask: Task<Void, Never>?
    private var expectedNavigation: WKNavigation?
    private var loadToken: UUID?
    private var allowsNextLoad = false

    func load(
      html: String,
      baseURL: URL?,
      in webView: WKWebView,
      timeout: Duration
    ) async -> Bool {
      finish(false)
      let token = UUID()
      return await withTaskCancellationHandler {
        await withCheckedContinuation { continuation in
          self.continuation = continuation
          loadToken = token
          allowsNextLoad = true
          expectedNavigation = webView.loadHTMLString(html, baseURL: baseURL)
          timeoutTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: timeout)
            guard !Task.isCancelled, self?.loadToken == token else { return }
            self?.finish(false)
          }
        }
      } onCancel: {
        Task { @MainActor [weak self, weak webView] in
          guard let self, self.loadToken == token, self.continuation != nil else { return }
          self.finish(false)
          webView?.stopLoading()
        }
      }
    }

    func cancel() {
      finish(false)
    }

    private func finish(_ loaded: Bool) {
      timeoutTask?.cancel()
      timeoutTask = nil
      expectedNavigation = nil
      loadToken = nil
      let pending = continuation
      continuation = nil
      pending?.resume(returning: loaded)
    }

    func webView(
      _ webView: WKWebView,
      decidePolicyFor navigationAction: WKNavigationAction,
      decisionHandler: @escaping @MainActor @Sendable (WKNavigationActionPolicy) -> Void
    ) {
      if allowsNextLoad, navigationAction.targetFrame?.isMainFrame != false {
        allowsNextLoad = false
        decisionHandler(.allow)
      } else {
        decisionHandler(.cancel)
      }
    }

    func webView(_ webView: WKWebView, didStartProvisionalNavigation navigation: WKNavigation!) {
      if navigation === expectedNavigation { allowsNextLoad = false }
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
      guard navigation === expectedNavigation else { return }
      finish(true)
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
      guard navigation === expectedNavigation else { return }
      finish(false)
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
      guard navigation === expectedNavigation else { return }
      finish(false)
    }
  }
#endif
