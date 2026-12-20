#if os(iOS)
  import CoreText
  import Foundation
  import SwiftSoup
  import UIKit
  import YueduCoreText

  nonisolated final class CoreTextEpubResourceLoader {
    private let rootURL: URL
    private let chapterURL: URL
    private let darkThemeInk: CoreTextDarkModeAdapter.InkColor?
    private var fonts: [String: UIFont] = [:]

    init(
      rootURL: URL,
      chapterURL: URL,
      customFontPath: String?,
      darkThemeInk: CoreTextDarkModeAdapter.InkColor?
    ) {
      self.rootURL = rootURL.standardizedFileURL.resolvingSymlinksInPath()
      self.chapterURL = chapterURL.standardizedFileURL.resolvingSymlinksInPath()
      self.darkThemeInk = darkThemeInk
      if let customFontPath {
        prepareFont(at: URL(fileURLWithPath: customFontPath))
      }
    }

    var imageLoader: @Sendable (String) -> UIImage? {
      let rootURL = rootURL
      let chapterURL = chapterURL
      let darkThemeInk = darkThemeInk
      return { source in
        Self.loadImage(source: source, chapterURL: chapterURL, rootURL: rootURL, darkThemeInk: darkThemeInk)
      }
    }

    /// Captures the resolved font table by value; call after `makeInput` so all
    /// `@font-face` declarations have been registered.
    var fontResolver: ([String], Int, Bool, CGFloat) -> UIFont? {
      let fonts = fonts
      return { families, weight, _, size in
        Self.resolveFont(fonts: fonts, families: families, weight: weight, size: size)
      }
    }

    func makeInput(userStylesheet: String, baseStylesheet: String = "") throws -> CSSFrontendInput {
      let html = try loadText(from: chapterURL)
      let document = try SwiftSoup.parse(html, chapterURL.absoluteString)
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
        stylesheets.append(contentsOf: try loadStylesheet(href: href, relativeTo: chapterURL, visited: &visited))
      }
      for style in try document.select("style") {
        prepareFonts(in: try style.html(), relativeTo: chapterURL)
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

    private func loadStylesheet(href: String, relativeTo baseURL: URL, visited: inout Set<URL>) throws -> [String] {
      guard let fileURL = resourceURL(for: href, relativeTo: baseURL) else {
        throw HTMLLayoutError.resourceFailure(href)
      }
      guard visited.insert(fileURL).inserted else { return [] }

      let css = try loadText(from: fileURL)
      var stylesheets: [String] = []
      for match in Self.importExpression.matches(in: css, range: NSRange(css.startIndex..., in: css)) {
        guard match.numberOfRanges > 1, let range = match.range(at: 1) as NSRange?,
          let importRange = Range(range, in: css)
        else {
          continue
        }
        let importedHref = String(css[importRange])
        stylesheets.append(
          contentsOf: try loadStylesheet(href: importedHref, relativeTo: fileURL, visited: &visited)
        )
      }
      stylesheets.append(css)
      prepareFonts(in: css, relativeTo: fileURL)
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

    private static func loadImage(
      source: String,
      chapterURL: URL,
      rootURL: URL,
      darkThemeInk: CoreTextDarkModeAdapter.InkColor?
    ) -> UIImage? {
      let decoded: UIImage?
      if source.hasPrefix("data:") {
        guard let separator = source.firstIndex(of: ",") else { return nil }
        let metadata = source[..<separator]
        let payload = String(source[source.index(after: separator)...])
        if metadata.contains(";base64") {
          guard let data = Data(base64Encoded: payload) else { return nil }
          decoded = UIImage(data: data)
        } else {
          guard let unescaped = payload.removingPercentEncoding, let data = unescaped.data(using: .utf8) else {
            return nil
          }
          decoded = UIImage(data: data)
        }
      } else {
        guard
          let fileURL = EpubResourceFileLocator.fileURL(forSource: source, chapterURL: chapterURL, rootURL: rootURL),
          let data = try? Data(contentsOf: fileURL)
        else {
          return nil
        }
        decoded = UIImage(data: data)
      }
      guard let decoded else { return nil }
      if let darkThemeInk {
        return CoreTextDarkModeAdapter.adaptLineArtImage(decoded, ink: darkThemeInk)
      }
      return decoded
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
      let font = ctFont as UIFont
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
      fonts: [String: UIFont],
      families: [String],
      weight: Int,
      size: CGFloat
    ) -> UIFont? {
      let uiWeight = Self.uiFontWeight(weight)
      for family in families {
        let key = Self.normalizedFamily(family)
        if let font = fonts[key] {
          return font.withSize(size)
        }
        if let font = UIFont(name: family, size: size) {
          return font
        }
        if let font = Self.genericFont(for: key, size: size, weight: uiWeight) {
          return font
        }
      }
      return .systemFont(ofSize: size, weight: uiWeight)
    }

    private static func genericFont(for family: String, size: CGFloat, weight: UIFont.Weight) -> UIFont? {
      switch family {
      case "serif":
        return UIFont(name: "Times New Roman", size: size) ?? .systemFont(ofSize: size, weight: weight)
      case "sans-serif", "system-ui", "-apple-system", "blinkmacsystemfont":
        return .systemFont(ofSize: size, weight: weight)
      case "monospace", "ui-monospace":
        return UIFont(name: "Menlo", size: size) ?? .monospacedSystemFont(ofSize: size, weight: weight)
      default:
        return nil
      }
    }

    private static func uiFontWeight(_ weight: Int) -> UIFont.Weight {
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
