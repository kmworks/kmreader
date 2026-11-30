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
    static func hit(
      in webView: WKWebView,
      at point: CGPoint,
      chapterIndex: Int,
      chapterURL: URL?,
      rootURL: URL?,
      completion: @escaping (EpubImageHit?) -> Void
    ) {
      guard let chapterURL, let rootURL,
        let expectedURL = EpubResourceScheme.url(for: chapterURL, rootURL: rootURL)
      else {
        completion(nil)
        return
      }
      let url = webView.url
      let window = webView.window
      webView.callAsyncJavaScript(
        """
        const viewport = window.visualViewport;
        const offsetX = viewport ? viewport.offsetLeft : 0;
        const offsetY = viewport ? viewport.offsetTop : 0;
        const toClientX = viewport && width > 0 ? viewport.width / width : 1;
        const toClientY = viewport && height > 0 ? viewport.height / height : 1;
        const element = document.elementFromPoint(offsetX + x * toClientX, offsetY + y * toClientY);
        const image = element && element.closest('img');
        if (!image) { return null; }
        const src = image.currentSrc || image.src || '';
        if (!src) { return null; }
        const r = image.getBoundingClientRect();
        return {
          src: src,
          alt: image.getAttribute('alt') || '',
          rect: {
            x: (r.left - offsetX) / toClientX,
            y: (r.top - offsetY) / toClientY,
            width: r.width / toClientX,
            height: r.height / toClientY
          }
        };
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
          guard let payload = value as? [String: Any], let src = payload["src"] as? String,
            let target = EpubImageTargetResolver.target(
              forSource: src,
              alt: payload["alt"] as? String,
              chapterIndex: chapterIndex,
              chapterURL: chapterURL,
              rootURL: rootURL
            )
          else {
            completion(nil)
            return
          }
          completion(EpubImageHit(target: target, rect: Self.rect(from: payload["rect"])))
        case .failure(let error):
          AppLogger(.reader).error("EPUB image hit test failed: \(error.localizedDescription)")
          completion(nil)
        }
      }
    }

    private static func rect(from value: Any?) -> CGRect {
      guard let dict = value as? [String: Any],
        let x = (dict["x"] as? NSNumber)?.doubleValue,
        let y = (dict["y"] as? NSNumber)?.doubleValue,
        let width = (dict["width"] as? NSNumber)?.doubleValue,
        let height = (dict["height"] as? NSNumber)?.doubleValue
      else { return .zero }
      return CGRect(x: x, y: y, width: width, height: height)
    }
  }
#endif
