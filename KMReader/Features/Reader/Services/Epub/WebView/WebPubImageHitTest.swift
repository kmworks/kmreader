#if os(iOS)
  import WebKit

  /// One-shot DOM hit test for the image under a touch.
  ///
  /// Mirrors `WebPubLinkHitTest`'s coordinate mapping and staleness rules: the
  /// answer is dropped if the web view moved to another window or another document
  /// before JavaScript replied, or if it is not currently showing `chapterURL`
  /// (a chapter switch can update configuration before the old page unloads).
  /// Only the resolved `currentSrc` is reported, so a `srcset` book yields the
  /// file the reader actually painted.
  @MainActor
  enum WebPubImageHitTest {
    static func target(
      in webView: WKWebView,
      at point: CGPoint,
      chapterIndex: Int,
      chapterURL: URL?,
      rootURL: URL?,
      completion: @escaping (EpubImageTarget?) -> Void
    ) {
      guard let chapterURL, let rootURL,
        let expectedURL = EpubResourceScheme.url(for: chapterURL, rootURL: rootURL),
        webView.bounds.width > 0, webView.bounds.height > 0
      else {
        completion(nil)
        return
      }
      let url = webView.url
      let window = webView.window
      webView.callAsyncJavaScript(
        """
        const viewport = window.visualViewport;
        const clientX = viewport ? viewport.offsetLeft + x * viewport.width / width : x;
        const clientY = viewport ? viewport.offsetTop + y * viewport.height / height : y;
        const element = document.elementFromPoint(clientX, clientY);
        const image = element && element.closest('img');
        if (!image) { return null; }
        const src = image.currentSrc || image.src || '';
        if (!src) { return null; }
        return { src: src, alt: image.getAttribute('alt') || '' };
        """,
        arguments: ["x": point.x, "y": point.y, "width": webView.bounds.width, "height": webView.bounds.height],
        in: nil,
        in: .page
      ) { [weak webView, weak window] result in
        guard let webView, let window, webView.window === window, webView.url == url,
          webView.url?.deletingFragment == expectedURL
        else {
          completion(nil)
          return
        }
        switch result {
        case .success(let value):
          guard let payload = value as? [String: Any], let src = payload["src"] as? String else {
            completion(nil)
            return
          }
          completion(
            EpubImageTargetResolver.target(
              forSource: src,
              alt: payload["alt"] as? String,
              chapterIndex: chapterIndex,
              chapterURL: chapterURL,
              rootURL: rootURL
            ))
        case .failure(let error):
          AppLogger(.reader).error("EPUB image hit test failed: \(error.localizedDescription)")
          completion(nil)
        }
      }
    }
  }
#endif
