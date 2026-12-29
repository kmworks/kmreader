#if os(iOS) || os(macOS)
  import CoreText
  import CryptoKit
  import Foundation
  import SwiftSoup
  import YueduCoreText
  import YueduCoreTextTypography

  #if os(iOS)
    import UIKit
  #elseif os(macOS)
    import AppKit
  #endif

  nonisolated final class CoreTextEpubResourceLoader {
    private static let logger = AppLogger(.reader)

    let rootURL: URL
    let chapterURL: URL
    let darkPalette: CoreTextDarkModeAdapter.Palette?
    private var fonts: [String: PlatformFont] = [:]

    init(
      rootURL: URL,
      chapterURL: URL,
      customFontPath: String?,
      darkPalette: CoreTextDarkModeAdapter.Palette?
    ) {
      self.rootURL = rootURL.standardizedFileURL.resolvingSymlinksInPath()
      self.chapterURL = chapterURL.standardizedFileURL.resolvingSymlinksInPath()
      self.darkPalette = darkPalette
      if let customFontPath {
        prepareFont(at: URL(fileURLWithPath: customFontPath))
      }
    }

    /// SVG files among the chapter's image sources, prepared for the offscreen renderer.
    /// SVGs take that path on every platform: `NSImage` accepts them on macOS, which
    /// would bypass rasterization, fragment views, and dark-mode line-art adaptation.
    /// Every other source the platform cannot decode is left out of the page: the engine
    /// draws nothing for it and keeps the text around it.
    static func vectorImages(
      among sources: Set<String>,
      backgrounds: Set<String>,
      rootURL: URL,
      chapterURL: URL
    ) throws -> (
      bySource: [String: PreparedVectorImage],
      renderable: [PreparedVectorImage],
      payloads: [String: String]
    ) {
      var bySource: [String: PreparedVectorImage] = [:]
      var renderable: [PreparedVectorImage] = []
      var seen: Set<PreparedVectorImage> = []
      var payloads: [String: String] = [:]
      // Sorted so the per-chapter budget always drops the same sources.
      for source in sources.sorted() {
        try Task.checkCancellation()
        let (path, fragment) = splitFragment(source)
        guard let data = imageData(source: path, chapterURL: chapterURL, rootURL: rootURL) else {
          skipImage(source, in: chapterURL)
          continue
        }
        guard isSVGImage(data) else {
          if CoreTextPlatform.decodedImage(data: data) == nil {
            skipImage(source, in: chapterURL)
          }
          continue
        }
        let digest = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
        // Like raster line art, CSS backgrounds (textures, ornaments) stay as authored.
        let image = PreparedVectorImage(
          digest: digest, fragment: fragment, adaptsToDarkMode: !backgrounds.contains(source))
        // Record every SVG source, even over budget, so none falls back to native decoding.
        bySource[source] = image
        guard seen.insert(image).inserted else { continue }
        guard renderable.count < CoreTextExternalEmbedRenderer.maximumEmbedsPerChapter else {
          skipImage(source, in: chapterURL, detail: "embed limit reached")
          continue
        }
        renderable.append(image)
        // Encode each distinct file once, however many fragments reference it.
        if payloads[digest] == nil {
          payloads[digest] = data.base64EncodedString()
        }
      }
      return (bySource, renderable, payloads)
    }

    private static func skipImage(_ source: String, in chapterURL: URL, detail: String? = nil) {
      let name = source.hasPrefix("data:") ? "data URL" : source
      let suffix = detail.map { " (\($0))" } ?? ""
      logger.warning("Skipping unreadable EPUB image \(name) in \(chapterURL.lastPathComponent)\(suffix)")
    }

    /// Splits a URI reference into its path and fragment (`sprite.svg#left`).
    private static func splitFragment(_ source: String) -> (path: String, fragment: String?) {
      guard let hash = source.firstIndex(of: "#") else { return (source, nil) }
      let fragment = String(source[source.index(after: hash)...])
      return (String(source[..<hash]), fragment.isEmpty ? nil : fragment)
    }

    private static let xmlSniffInitialByteLimit = 8192

    private enum XMLPrologScan {
      case svg
      case other
      case incomplete
    }

    /// Sniffs an SVG document from its XML prolog, honoring UTF-8/UTF-16 byte order,
    /// XML declarations, comments, DOCTYPE, and namespace-prefixed root elements.
    /// Grows the decoded prefix only while it still looks like an unfinished prolog
    /// (for example a long license comment), so binary files stop at the first chunk.
    private static func isSVGImage(_ data: Data) -> Bool {
      var limit = min(data.count, xmlSniffInitialByteLimit)
      while limit > 0 {
        let isComplete = limit >= data.count
        switch scanXMLProlog(decodeXMLHead(data.prefix(limit)), isComplete: isComplete) {
        case .svg: return true
        case .other: return false
        case .incomplete:
          if isComplete { return false }
          limit = min(data.count, limit * 8)
        }
      }
      return false
    }

    private static func scanXMLProlog(_ head: String, isComplete: Bool) -> XMLPrologScan {
      var rest = Substring(head)
      while true {
        rest = rest.drop(while: \.isWhitespace)
        if rest.isEmpty { return isComplete ? .other : .incomplete }
        if rest.hasPrefix("<?") {
          guard let end = rest.range(of: "?>") else { return isComplete ? .other : .incomplete }
          rest = rest[end.upperBound...]
        } else if rest.hasPrefix("<!--") {
          guard let end = rest.range(of: "-->") else { return isComplete ? .other : .incomplete }
          rest = rest[end.upperBound...]
        } else if rest.hasPrefix("<!") {
          guard let end = endOfDeclaration(in: rest) else { return isComplete ? .other : .incomplete }
          rest = rest[end...]
        } else if rest.hasPrefix("<") {
          let name = rest.dropFirst().prefix { !$0.isWhitespace && $0 != "/" && $0 != ">" }
          // The prefix may have cut the root tag name itself.
          if !isComplete, name.endIndex == rest.endIndex { return .incomplete }
          guard let first = name.first, first.isLetter || first == "_",
            name.allSatisfy(isXMLNameCharacter)
          else { return .other }
          let localName = name.split(separator: ":").last ?? name
          return localName.lowercased() == "svg" ? .svg : .other
        } else {
          return .other
        }
      }
    }

    private static func isXMLNameCharacter(_ character: Character) -> Bool {
      character.isLetter || character.isNumber || character == "_" || character == "-"
        || character == "." || character == ":"
    }

    /// Index just past the `>` closing a `<!...>` declaration, skipping comments,
    /// processing instructions, quoted literals, and an optional `[...]` internal
    /// subset (which may end `] >`).
    private static func endOfDeclaration(in text: Substring) -> Substring.Index? {
      var index = text.index(text.startIndex, offsetBy: 2)
      var quote: Character?
      var inSubset = false
      while index < text.endIndex {
        let rest = text[index...]
        if quote == nil {
          if rest.hasPrefix("<!--") {
            guard let end = rest.range(of: "-->") else { return nil }
            index = end.upperBound
            continue
          }
          if rest.hasPrefix("<?") {
            guard let end = rest.range(of: "?>") else { return nil }
            index = end.upperBound
            continue
          }
        }
        let character = text[index]
        if let active = quote {
          if character == active { quote = nil }
        } else {
          switch character {
          case "\"", "'": quote = character
          case "[": inSubset = true
          case "]": inSubset = false
          case ">": if !inSubset { return text.index(after: index) }
          default: break
          }
        }
        index = text.index(after: index)
      }
      return nil
    }

    /// Decodes leniently: the byte limit can cut a character in half, and only the ASCII
    /// markup before the root element matters.
    private static func decodeXMLHead(_ prefix: Data) -> String {
      let head = [UInt8](prefix)
      if head.starts(with: [0xEF, 0xBB, 0xBF]) {
        return String(decoding: head.dropFirst(3), as: UTF8.self)
      }
      if head.starts(with: [0xFF, 0xFE]) {
        return decodeUTF16(head.dropFirst(2), bigEndian: false)
      }
      if head.starts(with: [0xFE, 0xFF]) {
        return decodeUTF16(head.dropFirst(2), bigEndian: true)
      }
      if head.starts(with: [0x3C, 0x00]) {
        return decodeUTF16(head[...], bigEndian: false)
      }
      if head.starts(with: [0x00, 0x3C]) {
        return decodeUTF16(head[...], bigEndian: true)
      }
      return String(decoding: head, as: UTF8.self)
    }

    private static func decodeUTF16(_ bytes: ArraySlice<UInt8>, bigEndian: Bool) -> String {
      let units = stride(from: bytes.startIndex, to: bytes.endIndex - 1, by: 2).map { index in
        let first = UInt16(bytes[index])
        let second = UInt16(bytes[index + 1])
        return bigEndian ? first << 8 | second : second << 8 | first
      }
      return String(decoding: units, as: UTF16.self)
    }

    static func makeImageLoader(
      adaptedImages: [String: CoreTextAdaptedImage],
      rootURL: URL,
      chapterURL: URL
    ) -> @Sendable (String) -> PlatformImage? {
      return { source in
        if let adapted = adaptedImages[source], let image = adapted.makeImage() {
          return image
        }
        return loadImage(source: source, chapterURL: chapterURL, rootURL: rootURL)
      }
    }

    /// Adapts qualifying content images once per chapter; CSS background images
    /// (textures, ornaments on the canvas) are left as authored.
    static func prepareDarkLineArt(
      sources: Set<String>,
      excluding backgrounds: Set<String>,
      palette: CoreTextDarkModeAdapter.Palette?,
      rootURL: URL,
      chapterURL: URL
    ) -> [String: CoreTextAdaptedImage] {
      guard let palette else { return [:] }
      var adapted: [String: CoreTextAdaptedImage] = [:]
      for source in sources where !backgrounds.contains(source) {
        if Task.isCancelled { return [:] }
        if source.hasPrefix("data:") {
          guard let data = decodeDataURL(source),
            let image = CoreTextDarkModeAdapter.adaptLineArtImage(data: data, palette: palette)
          else { continue }
          adapted[source] = image
        } else if let fileURL = EpubResourceFileLocator.fileURL(
          forSource: source, chapterURL: chapterURL, rootURL: rootURL),
          let image = CoreTextDarkModeAdapter.adaptLineArtImage(at: fileURL, palette: palette)
        {
          adapted[source] = image
        }
      }
      return adapted
    }

    /// Captures the resolved font table by value; call after `makeInput` so all
    /// `@font-face` declarations have been registered.
    var fontResolver: ([String], Int, Bool, CGFloat) -> PlatformFont? {
      let fonts = fonts
      return { families, weight, _, size in
        Self.resolveFont(fonts: fonts, families: families, weight: weight, size: size)
      }
    }

    func makeInput(userStylesheet: String, baseStylesheet: String = "") throws -> CSSFrontendInput {
      let rawHTML = try loadText(from: chapterURL)
      let document = try SwiftSoup.parse(rawHTML, chapterURL.absoluteString)
      // Reader defaults use the CSS user origin (ReadiumCSS-before's cascade level):
      // they beat the UA sheet, while presentational hints and any author rule win.
      // Match Readium's default link color before publication rules take precedence.
      var readerDefaults = ["a { color: #0000EE; }"]
      if !baseStylesheet.isEmpty {
        readerDefaults.append(baseStylesheet)
      }
      var stylesheets: [String] = []
      var visited: Set<URL> = []
      for link in try document.select("link[rel~=stylesheet]") {
        let href = try link.attr("href").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !href.isEmpty else { continue }
        stylesheets.append(contentsOf: loadStylesheet(href: href, relativeTo: chapterURL, visited: &visited))
      }
      for style in try document.select("style") {
        let css = try style.html()
        prepareFonts(in: css, relativeTo: chapterURL)
        guard let darkPalette else { continue }
        // Keep `<style>` content raw: `style.html(_:)` or an XML-prolog `TextNode`
        // serializes escaped (`>` → `&gt;`), which drops child selectors once
        // YueduCoreText re-parses the document in HTML mode.
        for node in style.getChildNodes() {
          if let dataNode = node as? DataNode {
            let original = dataNode.getWholeData()
            let adapted = CoreTextDarkModeAdapter.adaptStylesheet(original, palette: darkPalette)
            if adapted != original { dataNode.setWholeData(adapted) }
          } else if let textNode = node as? TextNode {
            let adapted = CoreTextDarkModeAdapter.adaptStylesheet(textNode.getWholeText(), palette: darkPalette)
            try textNode.replaceWith(DataNode(Array(adapted.utf8), Array(chapterURL.absoluteString.utf8)))
          }
        }
      }
      let html: String
      if let darkPalette {
        // Adapt author colors before the cascade so decorations, ruby, markers,
        // generated text, and `currentColor` borders inherit the adapted color.
        for element in try document.select("[style]") {
          let inline = try element.attr("style")
          let adapted = CoreTextDarkModeAdapter.adaptDeclarations(inline, palette: darkPalette)
          if adapted != inline { try element.attr("style", adapted) }
        }
        for element in try document.select("font[color]") {
          let color = try element.attr("color")
          let adapted = CoreTextDarkModeAdapter.adaptColorAttribute(color, palette: darkPalette)
          if adapted != color { try element.attr("color", adapted) }
        }
        if let body = document.body(), body.hasAttr("text") {
          let color = try body.attr("text")
          let adapted = CoreTextDarkModeAdapter.adaptColorAttribute(color, palette: darkPalette)
          if adapted != color { try body.attr("text", adapted) }
        }
        document.outputSettings().prettyPrint(pretty: false)
        html = try document.outerHtml()
      } else {
        html = rawHTML
      }
      if !userStylesheet.isEmpty {
        // Override sheet carries !important declarations, which the engine's user
        // origin rejects, so it stays last in author order.
        stylesheets.append(userStylesheet)
      }
      let authorStylesheets = stylesheets.enumerated().map { index, text in
        AuthorStylesheet(
          source: .linked(href: "kmreader://stylesheet/\(index)"),
          text: text,
          sourceOrder: index,
          currentCompatibilityOrder: index,
          currentCompatibilityOnly: false,
          media: nil,
          isAlternate: false
        )
      }
      return CSSFrontendInput(
        html: html,
        stylesheets: authorStylesheets,
        diagnostics: [],
        userStylesheet: readerDefaults.joined(separator: "\n")
      )
    }

    /// A stylesheet that cannot be loaded is skipped, as browsers do.
    private func loadStylesheet(href: String, relativeTo baseURL: URL, visited: inout Set<URL>) -> [String] {
      guard let fileURL = resourceURL(for: href, relativeTo: baseURL) else {
        Self.logger.warning("Skipping unreadable EPUB stylesheet \(href) in \(baseURL.lastPathComponent)")
        return []
      }
      guard visited.insert(fileURL).inserted else { return [] }
      guard let css = try? loadText(from: fileURL) else {
        Self.logger.warning("Skipping unreadable EPUB stylesheet \(href) in \(baseURL.lastPathComponent)")
        return []
      }

      var stylesheets: [String] = []
      for match in Self.importExpression.matches(in: css, range: NSRange(css.startIndex..., in: css)) {
        guard match.numberOfRanges > 1, let range = match.range(at: 1) as NSRange?,
          let importRange = Range(range, in: css)
        else {
          continue
        }
        let importedHref = String(css[importRange])
        stylesheets.append(
          contentsOf: loadStylesheet(href: importedHref, relativeTo: fileURL, visited: &visited)
        )
      }
      prepareFonts(in: css, relativeTo: fileURL)
      if let darkPalette {
        stylesheets.append(CoreTextDarkModeAdapter.adaptStylesheet(css, palette: darkPalette))
      } else {
        stylesheets.append(css)
      }
      return stylesheets
    }

    private func loadText(from fileURL: URL) throws -> String {
      guard let data = try? Data(contentsOf: fileURL) else {
        throw HTMLLayoutError.resourceFailure(fileURL.lastPathComponent)
      }
      for encoding in Self.textEncodings {
        if let text = String(data: data, encoding: encoding) {
          return text
        }
      }
      throw HTMLLayoutError.layoutFailure("Unable to decode EPUB resource: \(fileURL.lastPathComponent)")
    }

    private static func loadImage(source: String, chapterURL: URL, rootURL: URL) -> PlatformImage? {
      imageData(source: source, chapterURL: chapterURL, rootURL: rootURL).flatMap(CoreTextPlatform.decodedImage)
    }

    private static func imageData(source: String, chapterURL: URL, rootURL: URL) -> Data? {
      if source.hasPrefix("data:") { return decodeDataURL(source) }
      return EpubResourceFileLocator.fileURL(forSource: source, chapterURL: chapterURL, rootURL: rootURL)
        .flatMap { try? Data(contentsOf: $0) }
    }

    private static func decodeDataURL(_ source: String) -> Data? {
      guard let separator = source.firstIndex(of: ",") else { return nil }
      let metadata = source[..<separator]
      let payload = String(source[source.index(after: separator)...])
      if metadata.contains(";base64") {
        return Data(base64Encoded: payload)
      }
      return payload.removingPercentEncoding?.data(using: .utf8)
    }

    private func resourceURL(for source: String, relativeTo baseURL: URL) -> URL? {
      EpubResourceFileLocator.fileURL(forSource: source, chapterURL: baseURL, rootURL: rootURL)
    }

    private static let fontFaceExpression = try! NSRegularExpression(
      pattern: #"@font-face\s*\{([^}]*)\}"#,
      options: [.caseInsensitive, .dotMatchesLineSeparators]
    )

    private static let fontFamilyExpression = try! NSRegularExpression(
      pattern: #"font-family\s*:\s*([^;]+)"#,
      options: [.caseInsensitive]
    )

    private func prepareFonts(in css: String, relativeTo baseURL: URL) {
      for match in Self.fontFaceExpression.matches(in: css, range: NSRange(css.startIndex..., in: css)) {
        guard let blockRange = Range(match.range(at: 1), in: css) else { continue }
        let block = String(css[blockRange])
        guard
          let familyMatch = Self.fontFamilyExpression.firstMatch(
            in: block,
            range: NSRange(block.startIndex..., in: block)
          ),
          let familyRange = Range(familyMatch.range(at: 1), in: block)
        else {
          continue
        }
        let family = String(block[familyRange])
        // CSS uses the first `src` that loads; CoreText reads TTF/OTF/WOFF/WOFF2 directly.
        for urlMatch in Self.cssURLExpression.matches(in: block, range: NSRange(block.startIndex..., in: block)) {
          guard urlMatch.numberOfRanges > 1, let range = urlMatch.range(at: 1) as NSRange?,
            let sourceRange = Range(range, in: block)
          else {
            continue
          }
          let source = String(block[sourceRange]).trimmingCharacters(in: CharacterSet(charactersIn: "\"'"))
          guard let fileURL = resourceURL(for: source, relativeTo: baseURL) else { continue }
          if prepareFont(at: fileURL, aliases: [family]) { break }
        }
      }
    }

    @discardableResult
    private func prepareFont(at fileURL: URL, aliases: [String] = []) -> Bool {
      // File-backed providers avoid copying SFNT fonts (e.g. large CJK custom fonts) into memory per chapter.
      guard let provider = CGDataProvider(url: fileURL as CFURL),
        let cgFont = CGFont(provider)
      else {
        return false
      }
      let ctFont = CTFontCreateWithGraphicsFont(cgFont, 12, nil, nil)
      // Direct CTFont instances keep embedded fonts scoped to this publication.
      let font = CoreTextPlatform.font(from: ctFont)
      let internalNames = [
        CTFontCopyFullName(ctFont) as String?,
        CTFontCopyFamilyName(ctFont) as String?,
        CTFontCopyPostScriptName(ctFont) as String?,
      ]
      // A @font-face family is a CSS alias and need not match the font's internal metadata.
      for name in aliases + internalNames.compactMap({ $0 }) {
        guard !name.isEmpty else { continue }
        fonts[Self.normalizedFamily(name)] = font
      }
      return true
    }

    private static func resolveFont(
      fonts: [String: PlatformFont],
      families: [String],
      weight: Int,
      size: CGFloat
    ) -> PlatformFont? {
      let fontWeight = Self.platformFontWeight(weight)
      for family in families {
        let key = Self.normalizedFamily(family)
        if let font = fonts[key] {
          return CoreTextPlatform.resized(font, to: size)
        }
        if let font = CoreTextPlatform.font(named: family, size: size) {
          return font
        }
        if let font = Self.genericFont(for: key, size: size, weight: fontWeight) {
          return font
        }
      }
      return CoreTextPlatform.systemFont(size: size, weight: fontWeight)
    }

    private static func genericFont(
      for family: String,
      size: CGFloat,
      weight: PlatformFont.Weight
    ) -> PlatformFont? {
      switch family {
      case "serif":
        return CoreTextPlatform.font(named: "Times New Roman", size: size)
          ?? CoreTextPlatform.systemFont(size: size, weight: weight)
      case "sans-serif", "system-ui", "-apple-system", "blinkmacsystemfont":
        return CoreTextPlatform.systemFont(size: size, weight: weight)
      case "monospace", "ui-monospace":
        return CoreTextPlatform.font(named: "Menlo", size: size)
          ?? CoreTextPlatform.monospacedFont(size: size, weight: weight)
      default:
        return nil
      }
    }

    private static func platformFontWeight(_ weight: Int) -> PlatformFont.Weight {
      switch weight {
      case ..<150: return .ultraLight
      case 150..<250: return .thin
      case 250..<350: return .light
      case 350..<450: return .regular
      case 450..<550: return .medium
      case 550..<650: return .semibold
      case 650..<750: return .bold
      case 750..<850: return .heavy
      default: return .black
      }
    }

    private static func normalizedFamily(_ name: String) -> String {
      name
        .trimmingCharacters(in: .whitespacesAndNewlines)
        .trimmingCharacters(in: CharacterSet(charactersIn: "\"'"))
        .lowercased()
    }

    private static let textEncodings: [String.Encoding] = [
      .utf8,
      .utf16,
      .utf16LittleEndian,
      .utf16BigEndian,
      .isoLatin1,
      .windowsCP1252,
    ]

    private static let importExpression = try! NSRegularExpression(
      pattern: #"@import\s+(?:url\(\s*)?["']?([^"'\)\s]+)"#,
      options: [.caseInsensitive]
    )

    private static let cssURLExpression = try! NSRegularExpression(
      pattern: #"url\(\s*([^)]+?)\s*\)"#,
      options: [.caseInsensitive]
    )
  }
#endif
