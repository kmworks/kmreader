#if os(iOS)
  import UIKit
  import WebKit
  import YueduCoreText

  /// Rasterizes MathML and vector SVG elements for the CoreText engine using an
  /// offscreen `WKWebView` (WebKit renders SVG and MathML Core natively), so
  /// chapters with formulas or vector figures stay on CoreText.
  @MainActor
  final class CoreTextExternalEmbedRenderer: NSObject {
    static let shared = CoreTextExternalEmbedRenderer()

    /// Upper bound on unique formulas/figures drawn for one chapter.
    private static let maximumEmbedsPerChapter = 128
    private static let maximumSnapshotExtent: CGFloat = 2048
    private static let navigationTimeout: Duration = .seconds(5)

    private var webView: WKWebView?
    private var schemeHandler: EpubResourceSchemeHandler?
    private var navigationWaiter: NavigationWaiter?

    private override init() {
      super.init()
    }

    func render(
      requests: [BrowserExternalRenderRequest],
      chapterURL: URL,
      rootURL: URL,
      theme: ReaderTheme,
      maximumWidth: CGFloat
    ) async -> [String: CoreTextRenderedEmbedImage] {
      var unique: [BrowserExternalRenderRequest] = []
      var seen: Set<String> = []
      for request in requests where seen.insert(request.sourceKey).inserted {
        unique.append(request)
        if unique.count >= Self.maximumEmbedsPerChapter { break }
      }
      guard !unique.isEmpty else { return [:] }

      let stageWidth = min(Self.maximumSnapshotExtent, max(1, maximumWidth))
      let webView = preparedWebView(rootURL: rootURL, stageWidth: stageWidth)
      let baseURL = EpubResourceScheme.url(for: chapterURL, rootURL: rootURL)
      let darkPalette = CoreTextDarkModeAdapter.Palette(theme: theme)

      var rendered: [String: CoreTextRenderedEmbedImage] = [:]
      for request in unique {
        if Task.isCancelled { break }
        if let image = await renderOne(
          request, in: webView, baseURL: baseURL, stageWidth: stageWidth, darkPalette: darkPalette)
        {
          rendered[request.sourceKey] = image
        }
      }
      return rendered
    }

    private func preparedWebView(rootURL: URL, stageWidth: CGFloat) -> WKWebView {
      if let webView, let schemeHandler {
        schemeHandler.configure(rootURL: rootURL, mediaTypesByRelativePath: [:])
        webView.frame = CGRect(x: 0, y: 0, width: stageWidth, height: Self.maximumSnapshotExtent)
        return webView
      }
      let configuration = WKWebViewConfiguration()
      let handler = EpubResourceSchemeHandler()
      handler.configure(rootURL: rootURL, mediaTypesByRelativePath: [:])
      configuration.registerEpubResourceSchemeHandler(handler)
      let webView = WKWebView(
        frame: CGRect(x: 0, y: 0, width: stageWidth, height: Self.maximumSnapshotExtent),
        configuration: configuration
      )
      webView.isOpaque = false
      webView.backgroundColor = .clear
      webView.scrollView.backgroundColor = .clear
      webView.scrollView.isScrollEnabled = false
      self.schemeHandler = handler
      self.webView = webView
      return webView
    }

    private func renderOne(
      _ request: BrowserExternalRenderRequest,
      in webView: WKWebView,
      baseURL: URL?,
      stageWidth: CGFloat,
      darkPalette: CoreTextDarkModeAdapter.Palette?
    ) async -> CoreTextRenderedEmbedImage? {
      let html = Self.documentHTML(
        for: request, stageWidth: stageWidth, darkPalette: darkPalette)
      guard await load(html: html, baseURL: baseURL, in: webView) else { return nil }
      // Let SVG images, web fonts, and layout settle before measuring.
      _ = try? await webView.evaluateJavaScript(
        "new Promise(resolve => { const done = () => requestAnimationFrame(() => requestAnimationFrame(resolve));"
          + " if (document.fonts && document.fonts.ready) { document.fonts.ready.then(done, done); } else { done(); } })"
      )
      guard !Task.isCancelled,
        let metrics = await measure(in: webView, isInlineMath: request.kind == .mathML && !request.isBlock),
        metrics.width >= 1, metrics.height >= 1,
        metrics.width <= Self.maximumSnapshotExtent, metrics.height <= Self.maximumSnapshotExtent
      else { return nil }

      // Snap outward to whole points so antialiased edges are never clipped.
      let minX = floor(metrics.x)
      let minY = floor(metrics.y)
      let maxX = ceil(metrics.x + metrics.width)
      let maxY = ceil(metrics.y + metrics.height)
      let snapshotConfiguration = WKSnapshotConfiguration()
      snapshotConfiguration.rect = CGRect(x: minX, y: minY, width: maxX - minX, height: maxY - minY)
      guard let snapshot = try? await webView.takeSnapshot(configuration: snapshotConfiguration),
        snapshot.size.width > 0, snapshot.size.height > 0,
        let pngData = snapshot.pngData()
      else { return nil }

      let baseline: CGFloat? = metrics.descentBelowBaseline.map { max(0, $0 + (maxY - (metrics.y + metrics.height))) }
      return CoreTextRenderedEmbedImage(
        pngData: pngData,
        scale: snapshot.scale,
        baselineOffsetFromBottom: baseline
      )
    }

    private func load(html: String, baseURL: URL?, in webView: WKWebView) async -> Bool {
      let waiter = NavigationWaiter()
      navigationWaiter = waiter
      webView.navigationDelegate = waiter
      defer {
        if navigationWaiter === waiter {
          webView.navigationDelegate = nil
          navigationWaiter = nil
        }
      }
      return await withTaskCancellationHandler {
        await withCheckedContinuation { continuation in
          waiter.start(continuation: continuation, timeout: Self.navigationTimeout) {
            webView.loadHTMLString(html, baseURL: baseURL)
          }
        }
      } onCancel: {
        Task { @MainActor in
          waiter.cancel()
          webView.stopLoading()
        }
      }
    }

    private struct Metrics {
      let x: CGFloat
      let y: CGFloat
      let width: CGFloat
      let height: CGFloat
      let descentBelowBaseline: CGFloat?
    }

    private func measure(in webView: WKWebView, isInlineMath: Bool) async -> Metrics? {
      let script = """
        (function() {
          var stage = document.getElementById('stage');
          if (!stage) { return null; }
          var el = stage.querySelector('math, svg') || stage;
          var r = el.getBoundingClientRect();
          var probe = document.getElementById('probe');
          var descent = probe ? Math.max(0, r.bottom - probe.getBoundingClientRect().bottom) : 0;
          return { x: r.left, y: r.top, w: r.width, h: r.height, descent: descent };
        })();
        """
      guard let raw = try? await webView.evaluateJavaScript(script) as? [String: Any],
        let x = (raw["x"] as? NSNumber)?.doubleValue,
        let y = (raw["y"] as? NSNumber)?.doubleValue,
        let width = (raw["w"] as? NSNumber)?.doubleValue,
        let height = (raw["h"] as? NSNumber)?.doubleValue,
        x.isFinite, y.isFinite, width.isFinite, height.isFinite
      else { return nil }
      let descent = (raw["descent"] as? NSNumber)?.doubleValue
      return Metrics(
        x: CGFloat(x),
        y: CGFloat(y),
        width: CGFloat(width),
        height: CGFloat(height),
        descentBelowBaseline: isInlineMath ? descent.map { CGFloat($0) } : nil
      )
    }

    private static func documentHTML(
      for request: BrowserExternalRenderRequest,
      stageWidth: CGFloat,
      darkPalette: CoreTextDarkModeAdapter.Palette?
    ) -> String {
      let color = cssColor(for: request, darkPalette: darkPalette)
      let markup = normalizedMarkup(request.markup, kind: request.kind)
      let fontSize = String(format: "%.3f", locale: Locale(identifier: "en_US_POSIX"), max(1, request.fontSize))
      let width = String(format: "%.2f", locale: Locale(identifier: "en_US_POSIX"), stageWidth)
      // Without a viewport meta tag iOS WebKit lays out at 980 CSS px and scales
      // down to the view, breaking the 1 CSS px == 1 view point snapshot mapping.
      // Inline embeds keep a zero-size baseline probe; block embeds omit it so no
      // empty anonymous line sits above them.
      let probe = request.isBlock ? "" : "<span id=\"probe\"></span>"
      return """
        <!DOCTYPE html>
        <html>
        <head>
        <meta charset="utf-8">
        <meta name="viewport" content="width=\(width), initial-scale=1.0, maximum-scale=1.0, user-scalable=no">
        <style>
        html, body { margin: 0; padding: 0; background: transparent; -webkit-text-size-adjust: 100%; }
        #stage { display: inline-block; max-width: \(width)px; font-size: \(fontSize)px; color: \(color); line-height: normal; }
        #probe { display: inline-block; width: 0; height: 0; vertical-align: baseline; }
        #stage > svg { vertical-align: baseline; }
        </style>
        </head>
        <body><span id="stage">\(probe)\(markup)</span></body>
        </html>
        """
    }

    private static func cssColor(
      for request: BrowserExternalRenderRequest,
      darkPalette: CoreTextDarkModeAdapter.Palette?
    ) -> String {
      var red = Double(request.textColor.red)
      var green = Double(request.textColor.green)
      var blue = Double(request.textColor.blue)
      let alpha = Double(request.textColor.alpha)
      if let darkPalette, !request.usesThemeTextColor,
        let adapted = CoreTextDarkModeAdapter.adaptedColor(
          red: red, green: green, blue: blue, alpha: alpha, palette: darkPalette)
      {
        red = adapted.red
        green = adapted.green
        blue = adapted.blue
      }
      return String(
        format: "rgba(%d, %d, %d, %.3f)",
        locale: Locale(identifier: "en_US_POSIX"),
        Int((min(1, max(0, red)) * 255).rounded()),
        Int((min(1, max(0, green)) * 255).rounded()),
        Int((min(1, max(0, blue)) * 255).rounded()),
        min(1, max(0, alpha))
      )
    }

    /// HTML5 parsing recognizes unprefixed `<math>`/`<svg>` (and restores SVG's
    /// camelCase attributes such as `viewBox`), so strip any namespace prefix
    /// from the serialized element and make sure its namespace is declared.
    private static func normalizedMarkup(_ markup: String, kind: BrowserExternalEmbedKind) -> String {
      let rootName = kind == .mathML ? "math" : "svg"
      let namespace =
        kind == .mathML ? "http://www.w3.org/1998/Math/MathML" : "http://www.w3.org/2000/svg"
      var result = markup
      if let prefixRange = result.range(
        of: "<([A-Za-z_][A-Za-z0-9_.-]*):\(rootName)\\b",
        options: [.regularExpression, .caseInsensitive]
      ) {
        let prefix = String(result[prefixRange].dropFirst().split(separator: ":").first ?? "")
        if !prefix.isEmpty {
          result = result.replacingOccurrences(of: "</\(prefix):", with: "</")
          result = result.replacingOccurrences(of: "<\(prefix):", with: "<")
        }
      }
      if let rootRange = result.range(of: "<\(rootName)\\b", options: [.regularExpression, .caseInsensitive]),
        let tagEnd = result[rootRange.lowerBound...].firstIndex(of: ">")
      {
        let openingTag = result[rootRange.lowerBound..<tagEnd].lowercased()
        if !openingTag.contains("xmlns=") {
          result.insert(contentsOf: " xmlns=\"\(namespace)\"", at: rootRange.upperBound)
        }
      }
      return result
    }

    private final class NavigationWaiter: NSObject, WKNavigationDelegate {
      private var continuation: CheckedContinuation<Bool, Never>?
      private var timeoutTask: Task<Void, Never>?

      func start(
        continuation: CheckedContinuation<Bool, Never>,
        timeout: Duration,
        load: () -> Void
      ) {
        self.continuation = continuation
        timeoutTask = Task { @MainActor [weak self] in
          try? await Task.sleep(for: timeout)
          guard !Task.isCancelled else { return }
          self?.finish(false)
        }
        load()
      }

      func cancel() {
        finish(false)
      }

      private func finish(_ loaded: Bool) {
        timeoutTask?.cancel()
        timeoutTask = nil
        let pending = continuation
        continuation = nil
        pending?.resume(returning: loaded)
      }

      func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        finish(true)
      }

      func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        finish(false)
      }

      func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error)
      {
        finish(false)
      }
    }
  }
#endif
