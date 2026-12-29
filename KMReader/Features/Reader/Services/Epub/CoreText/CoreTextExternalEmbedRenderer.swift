#if os(iOS) || os(macOS)
  import WebKit
  import YueduCoreText
  import YueduCoreTextTypography

  #if os(iOS)
    import UIKit
  #elseif os(macOS)
    import AppKit
  #endif

  /// Rasterizes MathML and vector SVG elements for the CoreText engine using an
  /// offscreen `WKWebView` (WebKit renders SVG and MathML Core natively), so
  /// chapters with formulas or vector figures stay on CoreText.
  ///
  /// Render jobs run strictly one at a time (concurrent chapter layouts and
  /// neighbor preloads queue), book scripts and network loads are blocked, and
  /// results are cached process-wide by `sourceKey` + stage width.
  @MainActor
  final class CoreTextExternalEmbedRenderer {
    static let shared = CoreTextExternalEmbedRenderer()

    struct RenderResult {
      let images: [String: CoreTextRenderedEmbedImage]
      let failedKinds: Set<BrowserExternalEmbedKind>
    }

    private struct CacheKey: Hashable {
      let sourceKey: String
      let stageWidth: Int
      /// Dark adaptation changes the output for the same `sourceKey`, so key by theme too.
      let themeKey: String
    }

    /// One queued embed; `makeRequest` runs only on a cache miss.
    private struct RenderJob {
      let sourceKey: String
      let kind: BrowserExternalEmbedKind
      let adaptsToDarkMode: Bool
      let makeRequest: () -> BrowserExternalRenderRequest?
    }

    private enum RenderOutcome {
      case rendered(CoreTextRenderedEmbedImage)
      /// Measured empty (e.g. `<math></math>` or a defs-only SVG): no picture, not a failure.
      case empty
      case failed
    }

    nonisolated static let maximumEmbedsPerChapter = 512
    private static let maximumCacheEntries = 256
    private static let maximumSnapshotExtent: CGFloat = 2048
    private static let maximumImageMagnification: CGFloat = 4
    private static let navigationTimeout: Duration = .seconds(5)
    private static let idleTeardownDelay: Duration = .seconds(60)

    private let logger = AppLogger(.reader)
    private var webView: WKWebView?
    private var schemeHandler: EpubResourceSchemeHandler?
    private let navigationWaiter = CoreTextEmbedNavigationWaiter()
    private var contentRuleList: WKContentRuleList?
    private var isCompilingRules = false
    private var idleTeardownTask: Task<Void, Never>?
    #if os(iOS)
      private var memoryWarningObserver: NSObjectProtocol?
    #endif

    // Single-owner FIFO queue so concurrent chapter layouts never share the web view mid-job.
    private var activeJobID: UUID?
    private var jobQueue: [(id: UUID, continuation: CheckedContinuation<Bool, Never>)] = []

    private var cache: [CacheKey: CoreTextRenderedEmbedImage] = [:]
    private var cacheOrder: [CacheKey] = []

    private init() {
      #if os(iOS)
        memoryWarningObserver = NotificationCenter.default.addObserver(
          forName: UIApplication.didReceiveMemoryWarningNotification,
          object: nil,
          queue: .main
        ) { _ in
          Task { @MainActor in
            CoreTextExternalEmbedRenderer.shared.handleMemoryWarning()
          }
        }
      #endif
    }

    func render(
      requests: [BrowserExternalRenderRequest],
      chapterURL: URL,
      rootURL: URL,
      theme: ReaderTheme,
      renderWidth: CGFloat
    ) async -> RenderResult {
      var jobs: [RenderJob] = []
      var seen: Set<String> = []
      var failedKinds: Set<BrowserExternalEmbedKind> = []
      for request in requests where seen.insert(request.sourceKey).inserted {
        if jobs.count < Self.maximumEmbedsPerChapter {
          jobs.append(
            RenderJob(
              sourceKey: request.sourceKey, kind: request.kind, adaptsToDarkMode: true, makeRequest: { request })
          )
        } else {
          failedKinds.insert(request.kind)
        }
      }
      if failedKinds.isEmpty == false {
        logger.warning(
          "CoreText embed limit (\(Self.maximumEmbedsPerChapter)) exceeded in \(chapterURL.lastPathComponent)")
      }
      return await renderJobs(
        jobs,
        failedKinds: failedKinds,
        chapterURL: chapterURL,
        rootURL: rootURL,
        theme: theme,
        renderWidth: renderWidth
      )
    }

    /// Renders SVG image files prepared by `CoreTextEpubResourceLoader` (already deduplicated
    /// and bounded per chapter). Markup for each view is built only on a cache miss, so one
    /// encoded file serves all of its fragments without duplicating its payload.
    func renderVectorImages(
      _ images: [PreparedVectorImage],
      payloads: [String: String],
      chapterURL: URL,
      rootURL: URL,
      theme: ReaderTheme,
      renderWidth: CGFloat
    ) async -> RenderResult {
      let jobs = images.map { image in
        RenderJob(sourceKey: image.sourceKey, kind: .vectorSVG, adaptsToDarkMode: image.adaptsToDarkMode) {
          guard let payload = payloads[image.digest] else { return nil }
          return Self.vectorImageRequest(image: image, payload: payload)
        }
      }
      return await renderJobs(
        jobs,
        failedKinds: [],
        chapterURL: chapterURL,
        rootURL: rootURL,
        theme: theme,
        renderWidth: renderWidth
      )
    }

    private func renderJobs(
      _ jobs: [RenderJob],
      failedKinds initialFailedKinds: Set<BrowserExternalEmbedKind>,
      chapterURL: URL,
      rootURL: URL,
      theme: ReaderTheme,
      renderWidth: CGFloat
    ) async -> RenderResult {
      var failedKinds = initialFailedKinds
      guard !jobs.isEmpty else { return RenderResult(images: [:], failedKinds: failedKinds) }

      let stageWidth = min(Self.maximumSnapshotExtent, max(1, renderWidth))
      let widthKey = Int(stageWidth.rounded())
      let darkPalette = CoreTextDarkModeAdapter.Palette(theme: theme)
      let themeKey =
        darkPalette.map {
          "\($0.ink.red),\($0.ink.green),\($0.ink.blue)|\($0.paper.red),\($0.paper.green),\($0.paper.blue)"
        } ?? "light"

      var rendered: [String: CoreTextRenderedEmbedImage] = [:]
      var pending: [RenderJob] = []
      for job in jobs {
        let key = CacheKey(sourceKey: job.sourceKey, stageWidth: widthKey, themeKey: themeKey)
        if let cached = cachedImage(for: key) {
          rendered[job.sourceKey] = cached
        } else {
          pending.append(job)
        }
      }
      guard !pending.isEmpty else { return RenderResult(images: rendered, failedKinds: failedKinds) }

      let jobID = UUID()
      guard await acquire(jobID) else {
        return RenderResult(images: [:], failedKinds: failedKinds)
      }
      defer {
        release(jobID)
        scheduleIdleTeardown()
      }

      // Fail closed: never render untrusted markup without the network-blocking rules.
      guard await installContentRulesIfNeeded() else {
        logger.warning("CoreText embed content rules unavailable; skipping embed rendering")
        for job in pending { failedKinds.insert(job.kind) }
        return RenderResult(images: rendered, failedKinds: failedKinds)
      }
      let webView = preparedWebView(rootURL: rootURL, stageWidth: stageWidth)
      let baseURL = EpubResourceScheme.url(for: chapterURL, rootURL: rootURL)
      defer {
        webView.frame = CGRect(x: 0, y: 0, width: stageWidth, height: Self.maximumSnapshotExtent)
      }

      for job in pending {
        if Task.isCancelled { break }
        let key = CacheKey(sourceKey: job.sourceKey, stageWidth: widthKey, themeKey: themeKey)
        // An earlier job may have rendered the same embed while this one waited.
        if let cached = cachedImage(for: key) {
          rendered[job.sourceKey] = cached
          continue
        }
        guard let request = job.makeRequest() else {
          failedKinds.insert(job.kind)
          continue
        }
        switch await renderOne(
          request,
          in: webView,
          baseURL: baseURL,
          stageWidth: stageWidth,
          darkPalette: job.adaptsToDarkMode ? darkPalette : nil
        ) {
        case .rendered(let image):
          store(image, for: key)
          rendered[job.sourceKey] = image
        case .empty:
          break
        case .failed:
          if !Task.isCancelled {
            logger.warning(
              "Failed to render CoreText embed kind=\(request.kind.rawValue) in \(chapterURL.lastPathComponent)")
            failedKinds.insert(request.kind)
          }
        }
      }
      return RenderResult(images: Task.isCancelled ? [:] : rendered, failedKinds: failedKinds)
    }

    /// Drawn through `<img>`, which isolates the file's styles and blocks its external
    /// loads. The fragment rides on the data URL so sprite views render distinctly.
    private static func vectorImageRequest(
      image: PreparedVectorImage, payload: String
    ) -> BrowserExternalRenderRequest {
      let fragmentSuffix = image.fragment.map { "#\(escapeAttribute($0))" } ?? ""
      return BrowserExternalRenderRequest(
        sourceKey: image.sourceKey,
        kind: .vectorSVG,
        markup: "<img src=\"data:image/svg+xml;base64,\(payload)\(fragmentSuffix)\">",
        fontSize: 16,
        textColor: .init(red: 0, green: 0, blue: 0, alpha: 1),
        usesThemeTextColor: false,
        isBlock: true,
        altText: nil,
        width: nil,
        height: nil
      )
    }

    private static func escapeAttribute(_ value: String) -> String {
      value
        .replacingOccurrences(of: "&", with: "&amp;")
        .replacingOccurrences(of: "\"", with: "&quot;")
        .replacingOccurrences(of: "<", with: "&lt;")
        .replacingOccurrences(of: ">", with: "&gt;")
    }

    // MARK: - Job queue

    private func acquire(_ id: UUID) async -> Bool {
      if activeJobID == nil {
        activeJobID = id
        idleTeardownTask?.cancel()
        idleTeardownTask = nil
        return true
      }
      return await withTaskCancellationHandler {
        await withCheckedContinuation { continuation in
          if Task.isCancelled {
            continuation.resume(returning: false)
          } else {
            jobQueue.append((id, continuation))
          }
        }
      } onCancel: {
        Task { @MainActor [weak self] in
          self?.cancelQueuedJob(id)
        }
      }
    }

    private func cancelQueuedJob(_ id: UUID) {
      if let index = jobQueue.firstIndex(where: { $0.id == id }) {
        let removed = jobQueue.remove(at: index)
        removed.continuation.resume(returning: false)
      } else if activeJobID == id {
        navigationWaiter.cancel()
      }
    }

    private func release(_ id: UUID) {
      guard activeJobID == id else { return }
      if jobQueue.isEmpty {
        activeJobID = nil
      } else {
        let next = jobQueue.removeFirst()
        activeJobID = next.id
        next.continuation.resume(returning: true)
      }
    }

    // MARK: - Cache

    private func cachedImage(for key: CacheKey) -> CoreTextRenderedEmbedImage? {
      guard let image = cache[key] else { return nil }
      cacheOrder.removeAll { $0 == key }
      cacheOrder.append(key)
      return image
    }

    private func store(_ image: CoreTextRenderedEmbedImage, for key: CacheKey) {
      cache[key] = image
      cacheOrder.removeAll { $0 == key }
      cacheOrder.append(key)
      while cacheOrder.count > Self.maximumCacheEntries {
        cache.removeValue(forKey: cacheOrder.removeFirst())
      }
    }

    // MARK: - Web view lifecycle

    private func installContentRulesIfNeeded() async -> Bool {
      if let contentRuleList {
        webView?.configuration.userContentController.add(contentRuleList)
        return true
      }
      guard !isCompilingRules else { return false }
      isCompilingRules = true
      defer { isCompilingRules = false }
      // Block network and local-file loads from untrusted SVG/MathML; only the
      // publication's own scheme, data:, and about:blank are allowed.
      let rules = """
        [
          {"trigger": {"url-filter": "^https?://"}, "action": {"type": "block"}},
          {"trigger": {"url-filter": "^file://"}, "action": {"type": "block"}}
        ]
        """
      let list = try? await WKContentRuleListStore.default().compileContentRuleList(
        forIdentifier: "kmreader-coretext-embed-offline",
        encodedContentRuleList: rules
      )
      contentRuleList = list
      if let list {
        webView?.configuration.userContentController.add(list)
        return true
      }
      return false
    }

    private func handleMemoryWarning() {
      cache.removeAll()
      cacheOrder.removeAll()
      releaseWebViewIfIdle()
    }

    private func preparedWebView(rootURL: URL, stageWidth: CGFloat) -> WKWebView {
      idleTeardownTask?.cancel()
      idleTeardownTask = nil
      if let webView, let schemeHandler {
        schemeHandler.configure(rootURL: rootURL, mediaTypesByRelativePath: [:])
        webView.frame = CGRect(x: 0, y: 0, width: stageWidth, height: Self.maximumSnapshotExtent)
        return webView
      }
      let configuration = WKWebViewConfiguration()
      configuration.websiteDataStore = .nonPersistent()
      configuration.defaultWebpagePreferences.allowsContentJavaScript = false
      if let contentRuleList {
        configuration.userContentController.add(contentRuleList)
      }
      let handler = EpubResourceSchemeHandler()
      handler.configure(rootURL: rootURL, mediaTypesByRelativePath: [:])
      configuration.registerEpubResourceSchemeHandler(handler)
      let webView = WKWebView(
        frame: CGRect(x: 0, y: 0, width: stageWidth, height: Self.maximumSnapshotExtent),
        configuration: configuration
      )
      #if os(iOS)
        webView.isOpaque = false
        webView.backgroundColor = .clear
        webView.scrollView.backgroundColor = .clear
        webView.scrollView.isScrollEnabled = false
      #elseif os(macOS)
        webView.setValue(false, forKey: "drawsBackground")
        webView.underPageBackgroundColor = .clear
      #endif
      webView.navigationDelegate = navigationWaiter
      self.schemeHandler = handler
      self.webView = webView
      return webView
    }

    private func scheduleIdleTeardown() {
      guard activeJobID == nil else { return }
      idleTeardownTask?.cancel()
      idleTeardownTask = Task { @MainActor [weak self] in
        try? await Task.sleep(for: Self.idleTeardownDelay)
        guard !Task.isCancelled else { return }
        self?.releaseWebViewIfIdle()
      }
    }

    private func releaseWebViewIfIdle() {
      guard activeJobID == nil, jobQueue.isEmpty else { return }
      webView?.navigationDelegate = nil
      webView = nil
      schemeHandler = nil
    }

    // MARK: - Single embed

    private struct Metrics {
      let x: CGFloat
      let y: CGFloat
      let width: CGFloat
      let height: CGFloat
      let descentBelowBaseline: CGFloat?
    }

    private func renderOne(
      _ request: BrowserExternalRenderRequest,
      in webView: WKWebView,
      baseURL: URL?,
      stageWidth: CGFloat,
      darkPalette: CoreTextDarkModeAdapter.Palette?
    ) async -> RenderOutcome {
      let isInlineMath = request.kind == .mathML && !request.isBlock
      let html = Self.documentHTML(for: request, stageWidth: stageWidth, darkPalette: darkPalette)
      guard await navigationWaiter.load(html: html, baseURL: baseURL, in: webView, timeout: Self.navigationTimeout),
        !Task.isCancelled
      else { return .failed }

      // Wait for fonts (`evaluateJavaScript` does not await promises, and offscreen
      // web views may never fire requestAnimationFrame). Network fonts are blocked
      // by the content rules, so `document.fonts.ready` cannot stall on the network.
      let ready = try? await webView.callAsyncJavaScript(
        """
        if (document.fonts && document.fonts.ready) { await document.fonts.ready; }
        var image = document.querySelector('#stage > img');
        if (image) { try { await image.decode(); } catch (e) { return false; } }
        return true;
        """,
        arguments: [:],
        in: nil,
        contentWorld: .page
      )
      guard !Task.isCancelled, ready as? Bool != false,
        var metrics = await measure(in: webView, isInlineMath: isInlineMath)
      else {
        return .failed
      }
      if metrics.width < 1 || metrics.height < 1 { return .empty }

      // The page may show a small image file wider than its own size, up to the column.
      // Scale the stage uniformly from the document origin so the image keeps its
      // aspect ratio, and declare the extra pixels as scale so its size stays the same.
      var magnification: CGFloat = 1
      if Self.isImageFileRequest(request) {
        let headroom = min(
          stageWidth / metrics.width, Self.maximumSnapshotExtent / metrics.height, Self.maximumImageMagnification)
        if headroom > 1 {
          let factor = String(format: "%.6f", locale: Locale(identifier: "en_US_POSIX"), headroom)
          let scaled = try? await webView.evaluateJavaScript(
            """
            var s = document.getElementById('stage');
            s.style.transformOrigin = '0 0';
            s.style.transform = 'scale(\(factor))';
            true;
            """)
          if scaled as? Bool == true {
            magnification = headroom
            metrics = Metrics(
              x: metrics.x * headroom,
              y: metrics.y * headroom,
              width: metrics.width * headroom,
              height: metrics.height * headroom,
              descentBelowBaseline: nil
            )
          }
        }
      }

      // Oversized formulas/figures are scaled down to fit instead of clipped or dropped.
      let overflow = max(metrics.width, metrics.height) / Self.maximumSnapshotExtent
      if overflow > 1 {
        let zoom = String(format: "%.6f", locale: Locale(identifier: "en_US_POSIX"), 1 / overflow)
        _ = try? await webView.evaluateJavaScript("document.getElementById('stage').style.zoom = '\(zoom)';")
        guard let rescaled = await measure(in: webView, isInlineMath: isInlineMath) else { return .failed }
        if rescaled.width < 1 || rescaled.height < 1 { return .empty }
        metrics = rescaled
      }

      // Grow the offscreen frame so snapshots never clip wide formulas or tall boxes.
      let minX = floor(metrics.x)
      let minY = floor(metrics.y)
      let maxX = ceil(metrics.x + metrics.width)
      let maxY = ceil(metrics.y + metrics.height)
      let neededWidth = max(webView.frame.width, maxX + 16)
      let neededHeight = max(webView.frame.height, maxY + 16)
      if neededWidth > webView.frame.width || neededHeight > webView.frame.height {
        webView.frame = CGRect(
          x: 0, y: 0,
          width: min(neededWidth, Self.maximumSnapshotExtent + 64),
          height: min(neededHeight, Self.maximumSnapshotExtent + 64)
        )
      }

      let snapshotConfiguration = WKSnapshotConfiguration()
      snapshotConfiguration.rect = CGRect(x: minX, y: minY, width: maxX - minX, height: maxY - minY)
      guard let snapshot = try? await webView.takeSnapshot(configuration: snapshotConfiguration),
        snapshot.size.width > 0, snapshot.size.height > 0,
        var pngData = CoreTextPlatform.pngData(of: snapshot)
      else { return .failed }

      #if os(iOS)
        var scale = snapshot.scale
      #elseif os(macOS)
        var scale = CoreTextPlatform.pixelSize(of: snapshot).width / snapshot.size.width
      #endif
      // Exported SVG diagrams often hard-code black strokes/fills; adapt them like
      // raster line art on dark paper.
      if request.kind == .vectorSVG, let darkPalette,
        let adapted = CoreTextDarkModeAdapter.adaptLineArtImage(data: pngData, palette: darkPalette),
        let adaptedImage = CoreTextPlatform.image(pngData: adapted.pngData, scale: 1)
      {
        pngData = adapted.pngData
        scale = adaptedImage.size.width / snapshot.size.width
      }

      let baseline: CGFloat? = metrics.descentBelowBaseline.map { max(0, $0 + (maxY - (metrics.y + metrics.height))) }
      return .rendered(
        CoreTextRenderedEmbedImage(
          pngData: pngData,
          scale: scale * magnification,
          baselineOffsetFromBottom: baseline
        )
      )
    }

    /// Image files arrive as an isolated `<img>` built by `CoreTextEpubResourceLoader`,
    /// unlike inline `<svg>`/`<math>` markup from the chapter.
    private static func isImageFileRequest(_ request: BrowserExternalRenderRequest) -> Bool {
      request.kind == .vectorSVG && request.markup.hasPrefix("<img ")
    }

    private func measure(in webView: WKWebView, isInlineMath: Bool) async -> Metrics? {
      let script = """
        (function() {
          var stage = document.getElementById('stage');
          if (!stage) { return null; }
          var el = stage.querySelector('math, svg, img') || stage;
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
      // MathML sizes to its content so wide formulas are measured whole; SVG uses
      // a column-width block stage so percentage widths resolve against the line.
      // Inline embeds keep a zero-size baseline probe; block embeds omit it so no
      // empty anonymous line sits above them.
      let stageLayout =
        request.kind == .mathML
        ? "display: inline-block; width: max-content;"
        : "display: block; width: \(width)px;"
      let probe = request.isBlock ? "" : "<span id=\"probe\"></span>"
      return """
        <!DOCTYPE html>
        <html>
        <head>
        <meta charset="utf-8">
        <meta name="viewport" content="width=\(width), initial-scale=1.0, maximum-scale=1.0, user-scalable=no">
        <style>
        html, body { margin: 0; padding: 0; background: transparent; -webkit-text-size-adjust: 100%; }
        #stage { \(stageLayout) font-size: \(fontSize)px; color: \(color); line-height: normal; }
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
  }
#endif
