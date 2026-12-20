#if os(iOS)
  import ImageIO
  import UIKit
  import UniformTypeIdentifiers

  /// Adapts publisher colors and transparent dark line art to dark reader themes
  /// before CoreText layout:
  /// - Author `color` (and decoration/emphasis/fill) declarations are rewritten
  ///   before the cascade, so underlines, emphasis marks, ruby, list markers,
  ///   generated text, and `currentColor` borders all follow the adapted color.
  /// - Mostly transparent, mostly dark, nearly colorless content images are
  ///   remapped once per chapter from dark-on-transparent to ink-on-paper tones.
  nonisolated enum CoreTextDarkModeAdapter {
    struct InkColor: Sendable, Equatable {
      let red: Double
      let green: Double
      let blue: Double

      init?(hex: String) {
        guard let color = UIColor(hex: hex) else { return nil }
        var red: CGFloat = 0
        var green: CGFloat = 0
        var blue: CGFloat = 0
        guard color.getRed(&red, green: &green, blue: &blue, alpha: nil) else { return nil }
        self.red = Double(red)
        self.green = Double(green)
        self.blue = Double(blue)
      }
    }

    struct Palette: Sendable, Equatable {
      let ink: InkColor
      let paper: InkColor

      init?(theme: ReaderTheme) {
        guard theme.isDark,
          let ink = InkColor(hex: theme.textColorHex),
          let paper = InkColor(hex: theme.backgroundColorHex)
        else { return nil }
        self.ink = ink
        self.paper = paper
      }
    }

    /// WCAG AA contrast floor for normal text.
    private static let minimumContrastRatio = 4.5
    /// Below this channel spread a color reads as neutral ink and takes the theme's text color.
    private static let neutralChromaThreshold = 0.12

    // MARK: - Color adaptation

    /// Returns an adapted RGBA color, or `nil` when the color (composited over
    /// the theme paper) already meets contrast. Alpha is preserved.
    static func adaptedColor(
      red: Double,
      green: Double,
      blue: Double,
      alpha: Double,
      palette: Palette
    ) -> (red: Double, green: Double, blue: Double, alpha: Double)? {
      let paperLuminance = relativeLuminance(
        red: palette.paper.red, green: palette.paper.green, blue: palette.paper.blue)
      func contrastWithPaper(_ r: Double, _ g: Double, _ b: Double) -> Double {
        let cr = r * alpha + palette.paper.red * (1 - alpha)
        let cg = g * alpha + palette.paper.green * (1 - alpha)
        let cb = b * alpha + palette.paper.blue * (1 - alpha)
        return contrastRatio(foreground: relativeLuminance(red: cr, green: cg, blue: cb), background: paperLuminance)
      }
      if contrastWithPaper(red, green, blue) >= minimumContrastRatio { return nil }

      let chroma = max(red, green, blue) - min(red, green, blue)
      if chroma < neutralChromaThreshold {
        return (palette.ink.red, palette.ink.green, palette.ink.blue, alpha)
      }
      let hsl = rgbToHSL(red: red, green: green, blue: blue)
      let lightest = hslToRGB(hue: hsl.hue, saturation: hsl.saturation, lightness: 1)
      guard contrastWithPaper(lightest.red, lightest.green, lightest.blue) >= minimumContrastRatio else {
        return (palette.ink.red, palette.ink.green, palette.ink.blue, alpha)
      }
      var low = hsl.lightness
      var high = 1.0
      for _ in 0..<20 {
        let mid = (low + high) / 2
        let rgb = hslToRGB(hue: hsl.hue, saturation: hsl.saturation, lightness: mid)
        if contrastWithPaper(rgb.red, rgb.green, rgb.blue) >= minimumContrastRatio {
          high = mid
        } else {
          low = mid
        }
      }
      let adapted = hslToRGB(hue: hsl.hue, saturation: hsl.saturation, lightness: high)
      return (adapted.red, adapted.green, adapted.blue, alpha)
    }

    // MARK: - CSS rewriting (before the cascade)

    /// Rewrites color declarations inside style-rule blocks of a stylesheet.
    /// Comments, strings, selectors, `@media` preludes, and other properties
    /// are left untouched.
    static func adaptStylesheet(_ css: String, palette: Palette) -> String {
      let bytes = Array(css.utf8)
      var output = Data()
      output.reserveCapacity(bytes.count + 64)
      // `true` while inside a declaration block (`p { ... }`, `@font-face { ... }`),
      // `false` inside conditional rule lists (`@media { ... }`, `@supports { ... }`).
      var blockStack: [Bool] = []
      var segmentStart = 0
      var index = 0

      func flushDeclarations(upTo end: Int) {
        guard blockStack.last == true, segmentStart < end else {
          output.append(contentsOf: bytes[segmentStart..<end])
          return
        }
        let text = String(decoding: bytes[segmentStart..<end], as: UTF8.self)
        output.append(contentsOf: adaptDeclarations(text, palette: palette, strippingComments: true).utf8)
      }

      while index < bytes.count {
        let byte = bytes[index]
        // Comments
        if byte == UInt8(ascii: "/"), index + 1 < bytes.count, bytes[index + 1] == UInt8(ascii: "*") {
          index += 2
          while index + 1 < bytes.count, !(bytes[index] == UInt8(ascii: "*") && bytes[index + 1] == UInt8(ascii: "/")) {
            index += 1
          }
          index = min(bytes.count, index + 2)
          continue
        }
        // Strings
        if byte == UInt8(ascii: "\"") || byte == UInt8(ascii: "'") {
          let quote = byte
          index += 1
          while index < bytes.count, bytes[index] != quote {
            if bytes[index] == UInt8(ascii: "\\") { index += 1 }
            index += 1
          }
          index = min(bytes.count, index + 1)
          continue
        }
        // Parenthesized values (url(...), rgb(...), calc(...)), skipping quoted strings
        if byte == UInt8(ascii: "(") {
          var depth = 1
          index += 1
          while index < bytes.count, depth > 0 {
            let inner = bytes[index]
            if inner == UInt8(ascii: "\"") || inner == UInt8(ascii: "'") {
              index += 1
              while index < bytes.count, bytes[index] != inner {
                if bytes[index] == UInt8(ascii: "\\") { index += 1 }
                index += 1
              }
            } else if inner == UInt8(ascii: "(") {
              depth += 1
            } else if inner == UInt8(ascii: ")") {
              depth -= 1
            }
            index += 1
          }
          continue
        }
        switch byte {
        case UInt8(ascii: "{"):
          let header = String(decoding: bytes[segmentStart..<index], as: UTF8.self)
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
          let isConditionalGroup =
            header.hasPrefix("@media") || header.hasPrefix("@supports") || header.hasPrefix("@container")
            || header.hasPrefix("@layer") || header.hasPrefix("@scope") || header.contains("keyframes")
          blockStack.append(!isConditionalGroup)
          output.append(contentsOf: bytes[segmentStart...index])
          index += 1
          segmentStart = index
        case UInt8(ascii: ";"):
          flushDeclarations(upTo: index)
          output.append(byte)
          index += 1
          segmentStart = index
        case UInt8(ascii: "}"):
          flushDeclarations(upTo: index)
          output.append(byte)
          if !blockStack.isEmpty { blockStack.removeLast() }
          index += 1
          segmentStart = index
        default:
          index += 1
        }
      }
      output.append(contentsOf: bytes[segmentStart..<bytes.count])
      return String(decoding: output, as: UTF8.self)
    }

    /// Rewrites color declarations in a declaration list (inline `style` or one rule body).
    /// Stylesheet rule bodies strip comments first, matching the engine's rule parser;
    /// inline `style` attributes do not, because the engine parses those verbatim.
    static func adaptDeclarations(
      _ declarations: String,
      palette: Palette,
      strippingComments shouldStripComments: Bool = false
    ) -> String {
      let source = shouldStripComments ? strippingComments(declarations) : declarations
      let parts = splitTopLevel(source, separator: UInt8(ascii: ";"))
      var changed = false
      let adapted = parts.map { part -> String in
        guard let rewritten = adaptDeclaration(part, palette: palette) else { return part }
        changed = true
        return rewritten
      }
      return changed ? adapted.joined(separator: ";") : declarations
    }

    private static func strippingComments(_ text: String) -> String {
      guard text.contains("/*") else { return text }
      let bytes = Array(text.utf8)
      var output: [UInt8] = []
      output.reserveCapacity(bytes.count)
      var index = 0
      var quote: UInt8?
      while index < bytes.count {
        let byte = bytes[index]
        if let active = quote {
          output.append(byte)
          if byte == UInt8(ascii: "\\"), index + 1 < bytes.count {
            index += 1
            output.append(bytes[index])
          } else if byte == active {
            quote = nil
          }
          index += 1
        } else if byte == UInt8(ascii: "\"") || byte == UInt8(ascii: "'") {
          quote = byte
          output.append(byte)
          index += 1
        } else if byte == UInt8(ascii: "/"), index + 1 < bytes.count, bytes[index + 1] == UInt8(ascii: "*") {
          index += 2
          while index + 1 < bytes.count, !(bytes[index] == UInt8(ascii: "*") && bytes[index + 1] == UInt8(ascii: "/")) {
            index += 1
          }
          index = min(bytes.count, index + 2)
        } else {
          output.append(byte)
          index += 1
        }
      }
      return String(decoding: output, as: UTF8.self)
    }

    /// Rewrites a presentational color attribute (`<font color>`, `<body text>`).
    static func adaptColorAttribute(_ value: String, palette: Palette) -> String {
      let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
      guard let rgba = parseCSSColor(trimmed),
        let adapted = adaptedColor(
          red: rgba.red, green: rgba.green, blue: rgba.blue, alpha: rgba.alpha, palette: palette)
      else { return value }
      return cssColorString(adapted)
    }

    private static let adaptedProperties: Set<String> = [
      "color",
      "-webkit-text-fill-color",
      "text-decoration-color",
      "text-emphasis-color",
      "-webkit-text-emphasis-color",
    ]

    private static func adaptDeclaration(_ declaration: String, palette: Palette) -> String? {
      let bytes = Array(declaration.utf8)
      var index = 0
      var colon: Int?
      var depth = 0
      while index < bytes.count {
        let byte = bytes[index]
        if byte == UInt8(ascii: "(") { depth += 1 }
        if byte == UInt8(ascii: ")") { depth -= 1 }
        if byte == UInt8(ascii: ":"), depth == 0 {
          colon = index
          break
        }
        index += 1
      }
      guard let colon else { return nil }
      let property = String(decoding: bytes[0..<colon], as: UTF8.self)
        .trimmingCharacters(in: .whitespacesAndNewlines)
        .lowercased()
      guard adaptedProperties.contains(property) else { return nil }

      let rawValue = String(decoding: bytes[(colon + 1)...], as: UTF8.self)
      let trailingWhitespace = String(rawValue.reversed().prefix(while: { $0.isWhitespace }).reversed())
      var value = rawValue.trimmingCharacters(in: .whitespacesAndNewlines)
      var importantSuffix = ""
      if let bang = value.range(of: #"!\s*important\s*$"#, options: [.regularExpression, .caseInsensitive]) {
        importantSuffix = " " + value[bang].trimmingCharacters(in: .whitespacesAndNewlines)
        value = String(value[..<bang.lowerBound]).trimmingCharacters(in: .whitespacesAndNewlines)
      }
      guard let rgba = parseCSSColor(value),
        let adapted = adaptedColor(
          red: rgba.red, green: rgba.green, blue: rgba.blue, alpha: rgba.alpha, palette: palette)
      else { return nil }
      let leading = String(decoding: bytes[0...colon], as: UTF8.self)
      return "\(leading) \(cssColorString(adapted))\(importantSuffix)\(trailingWhitespace)"
    }

    private static func cssColorString(_ color: (red: Double, green: Double, blue: Double, alpha: Double)) -> String {
      let red = Int((min(1, max(0, color.red)) * 255).rounded())
      let green = Int((min(1, max(0, color.green)) * 255).rounded())
      let blue = Int((min(1, max(0, color.blue)) * 255).rounded())
      if color.alpha >= 0.999 {
        return String(format: "#%02X%02X%02X", red, green, blue)
      }
      return String(
        format: "rgba(%d, %d, %d, %.3f)",
        locale: Locale(identifier: "en_US_POSIX"),
        red, green, blue, min(1, max(0, color.alpha))
      )
    }

    private static func splitTopLevel(_ text: String, separator: UInt8) -> [String] {
      let bytes = Array(text.utf8)
      var parts: [String] = []
      var start = 0
      var depth = 0
      var quote: UInt8?
      var index = 0
      while index < bytes.count {
        let byte = bytes[index]
        if let active = quote {
          if byte == UInt8(ascii: "\\") { index += 1 } else if byte == active { quote = nil }
        } else if byte == UInt8(ascii: "\"") || byte == UInt8(ascii: "'") {
          quote = byte
        } else if byte == UInt8(ascii: "(") {
          depth += 1
        } else if byte == UInt8(ascii: ")") {
          depth = max(0, depth - 1)
        } else if byte == separator, depth == 0 {
          parts.append(String(decoding: bytes[start..<index], as: UTF8.self))
          start = index + 1
        }
        index += 1
      }
      parts.append(String(decoding: bytes[start..<bytes.count], as: UTF8.self))
      return parts
    }

    // MARK: - CSS color parsing

    /// Parses only the color syntaxes YueduCoreText's cascade accepts (`#rgb`,
    /// `#rrggbb`, comma `rgb()`/`rgba()`, named colors), so dark themes never
    /// start applying declarations that light themes ignore.
    static func parseCSSColor(_ raw: String) -> (red: Double, green: Double, blue: Double, alpha: Double)? {
      let value = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
      if value.hasPrefix("#") {
        let hex = Array(value.dropFirst().utf8)
        func nibble(_ byte: UInt8) -> Double? {
          switch byte {
          case 0x30...0x39: return Double(byte - 0x30)
          case 0x61...0x66: return Double(byte - 0x61 + 10)
          default: return nil
          }
        }
        let nibbles = hex.compactMap(nibble)
        guard nibbles.count == hex.count else { return nil }
        switch nibbles.count {
        case 3:
          return (nibbles[0] / 15, nibbles[1] / 15, nibbles[2] / 15, 1)
        case 6:
          return (
            (nibbles[0] * 16 + nibbles[1]) / 255,
            (nibbles[2] * 16 + nibbles[3]) / 255,
            (nibbles[4] * 16 + nibbles[5]) / 255,
            1
          )
        default:
          return nil
        }
      }
      if value.hasPrefix("rgb("), value.hasSuffix(")") {
        let comps = value.dropFirst(4).dropLast().split(separator: ",").compactMap {
          Double($0.trimmingCharacters(in: .whitespaces))
        }
        guard comps.count == 3 else { return nil }
        return (min(1, max(0, comps[0] / 255)), min(1, max(0, comps[1] / 255)), min(1, max(0, comps[2] / 255)), 1)
      }
      if value.hasPrefix("rgba("), value.hasSuffix(")") {
        let comps = value.dropFirst(5).dropLast().split(separator: ",").compactMap {
          Double($0.trimmingCharacters(in: .whitespaces))
        }
        guard comps.count == 4 else { return nil }
        return (
          min(1, max(0, comps[0] / 255)),
          min(1, max(0, comps[1] / 255)),
          min(1, max(0, comps[2] / 255)),
          min(1, max(0, comps[3]))
        )
      }
      if let hex = namedColors[value] {
        return (
          Double((hex >> 16) & 0xFF) / 255,
          Double((hex >> 8) & 0xFF) / 255,
          Double(hex & 0xFF) / 255,
          1
        )
      }
      return nil
    }

    /// Standard CSS Color 4 named colors (`0xRRGGBB`).
    private static let namedColors: [String: UInt32] = [
      "aliceblue": 0xF0F8FF, "antiquewhite": 0xFAEBD7, "aqua": 0x00FFFF, "aquamarine": 0x7FFFD4,
      "azure": 0xF0FFFF, "beige": 0xF5F5DC, "bisque": 0xFFE4C4, "black": 0x000000,
      "blanchedalmond": 0xFFEBCD, "blue": 0x0000FF, "blueviolet": 0x8A2BE2, "brown": 0xA52A2A,
      "burlywood": 0xDEB887, "cadetblue": 0x5F9EA0, "chartreuse": 0x7FFF00, "chocolate": 0xD2691E,
      "coral": 0xFF7F50, "cornflowerblue": 0x6495ED, "cornsilk": 0xFFF8DC, "crimson": 0xDC143C,
      "cyan": 0x00FFFF, "darkblue": 0x00008B, "darkcyan": 0x008B8B, "darkgoldenrod": 0xB8860B,
      "darkgray": 0xA9A9A9, "darkgreen": 0x006400, "darkgrey": 0xA9A9A9, "darkkhaki": 0xBDB76B,
      "darkmagenta": 0x8B008B, "darkolivegreen": 0x556B2F, "darkorange": 0xFF8C00, "darkorchid": 0x9932CC,
      "darkred": 0x8B0000, "darksalmon": 0xE9967A, "darkseagreen": 0x8FBC8F, "darkslateblue": 0x483D8B,
      "darkslategray": 0x2F4F4F, "darkslategrey": 0x2F4F4F, "darkturquoise": 0x00CED1, "darkviolet": 0x9400D3,
      "deeppink": 0xFF1493, "deepskyblue": 0x00BFFF, "dimgray": 0x696969, "dimgrey": 0x696969,
      "dodgerblue": 0x1E90FF, "firebrick": 0xB22222, "floralwhite": 0xFFFAF0, "forestgreen": 0x228B22,
      "fuchsia": 0xFF00FF, "gainsboro": 0xDCDCDC, "ghostwhite": 0xF8F8FF, "gold": 0xFFD700,
      "goldenrod": 0xDAA520, "gray": 0x808080, "green": 0x008000, "greenyellow": 0xADFF2F,
      "grey": 0x808080, "honeydew": 0xF0FFF0, "hotpink": 0xFF69B4, "indianred": 0xCD5C5C,
      "indigo": 0x4B0082, "ivory": 0xFFFFF0, "khaki": 0xF0E68C, "lavender": 0xE6E6FA,
      "lavenderblush": 0xFFF0F5, "lawngreen": 0x7CFC00, "lemonchiffon": 0xFFFACD, "lightblue": 0xADD8E6,
      "lightcoral": 0xF08080, "lightcyan": 0xE0FFFF, "lightgoldenrodyellow": 0xFAFAD2, "lightgray": 0xD3D3D3,
      "lightgreen": 0x90EE90, "lightgrey": 0xD3D3D3, "lightpink": 0xFFB6C1, "lightsalmon": 0xFFA07A,
      "lightseagreen": 0x20B2AA, "lightskyblue": 0x87CEFA, "lightslategray": 0x778899, "lightslategrey": 0x778899,
      "lightsteelblue": 0xB0C4DE, "lightyellow": 0xFFFFE0, "lime": 0x00FF00, "limegreen": 0x32CD32,
      "linen": 0xFAF0E6, "magenta": 0xFF00FF, "maroon": 0x800000, "mediumaquamarine": 0x66CDAA,
      "mediumblue": 0x0000CD, "mediumorchid": 0xBA55D3, "mediumpurple": 0x9370DB, "mediumseagreen": 0x3CB371,
      "mediumslateblue": 0x7B68EE, "mediumspringgreen": 0x00FA9A, "mediumturquoise": 0x48D1CC,
      "mediumvioletred": 0xC71585, "midnightblue": 0x191970, "mintcream": 0xF5FFFA, "mistyrose": 0xFFE4E1,
      "moccasin": 0xFFE4B5, "navajowhite": 0xFFDEAD, "navy": 0x000080, "oldlace": 0xFDF5E6,
      "olive": 0x808000, "olivedrab": 0x6B8E23, "orange": 0xFFA500, "orangered": 0xFF4500,
      "orchid": 0xDA70D6, "palegoldenrod": 0xEEE8AA, "palegreen": 0x98FB98, "paleturquoise": 0xAFEEEE,
      "palevioletred": 0xDB7093, "papayawhip": 0xFFEFD5, "peachpuff": 0xFFDAB9, "peru": 0xCD853F,
      "pink": 0xFFC0CB, "plum": 0xDDA0DD, "powderblue": 0xB0E0E6, "purple": 0x800080,
      "rebeccapurple": 0x663399, "red": 0xFF0000, "rosybrown": 0xBC8F8F, "royalblue": 0x4169E1,
      "saddlebrown": 0x8B4513, "salmon": 0xFA8072, "sandybrown": 0xF4A460, "seagreen": 0x2E8B57,
      "seashell": 0xFFF5EE, "sienna": 0xA0522D, "silver": 0xC0C0C0, "skyblue": 0x87CEEB,
      "slateblue": 0x6A5ACD, "slategray": 0x708090, "slategrey": 0x708090, "snow": 0xFFFAFA,
      "springgreen": 0x00FF7F, "steelblue": 0x4682B4, "tan": 0xD2B48C, "teal": 0x008080,
      "thistle": 0xD8BFD8, "tomato": 0xFF6347, "turquoise": 0x40E0D0, "violet": 0xEE82EE,
      "wheat": 0xF5DEB3, "white": 0xFFFFFF, "whitesmoke": 0xF5F5F5, "yellow": 0xFFFF00,
      "yellowgreen": 0x9ACD32,
    ]

    // MARK: - Transparent dark line art (prepared once per chapter)

    private static let maximumAdaptedPixelSize = 4096

    /// Classifies from a ≤96 px ImageIO thumbnail (opaque images are rejected
    /// from their metadata without decoding) and, for transparent dark line
    /// art, remaps luminance between theme ink (dark marks) and paper (light
    /// fills) while keeping alpha and interior shading.
    static func adaptLineArtImage(at fileURL: URL, palette: Palette) -> CoreTextAdaptedImage? {
      guard
        let source = CGImageSourceCreateWithURL(fileURL as CFURL, [kCGImageSourceShouldCache: false] as CFDictionary)
      else { return nil }
      return adaptLineArtImage(from: source, palette: palette)
    }

    static func adaptLineArtImage(data: Data, palette: Palette) -> CoreTextAdaptedImage? {
      guard let source = CGImageSourceCreateWithData(data as CFData, [kCGImageSourceShouldCache: false] as CFDictionary)
      else { return nil }
      return adaptLineArtImage(from: source, palette: palette)
    }

    private static func adaptLineArtImage(from source: CGImageSource, palette: Palette) -> CoreTextAdaptedImage? {
      guard CGImageSourceGetCount(source) == 1,
        let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
        (properties[kCGImagePropertyHasAlpha] as? Bool) == true,
        let pixelWidth = (properties[kCGImagePropertyPixelWidth] as? NSNumber)?.doubleValue,
        let pixelHeight = (properties[kCGImagePropertyPixelHeight] as? NSNumber)?.doubleValue,
        pixelWidth > 0, pixelHeight > 0
      else { return nil }

      let thumbnailOptions: [CFString: Any] = [
        kCGImageSourceCreateThumbnailFromImageAlways: true,
        kCGImageSourceCreateThumbnailWithTransform: true,
        kCGImageSourceThumbnailMaxPixelSize: 96,
        kCGImageSourceShouldCacheImmediately: true,
      ]
      guard let thumbnail = CGImageSourceCreateThumbnailAtIndex(source, 0, thumbnailOptions as CFDictionary),
        isDarkLineArt(thumbnail)
      else { return nil }

      let maxDimension = max(pixelWidth, pixelHeight)
      let fullOptions: [CFString: Any] = [
        kCGImageSourceCreateThumbnailFromImageAlways: true,
        kCGImageSourceCreateThumbnailWithTransform: true,
        kCGImageSourceThumbnailMaxPixelSize: min(maxDimension, Double(maximumAdaptedPixelSize)),
        kCGImageSourceShouldCacheImmediately: true,
      ]
      guard let image = CGImageSourceCreateThumbnailAtIndex(source, 0, fullOptions as CFDictionary) else { return nil }
      let width = image.width
      let height = image.height
      guard
        let context = CGContext(
          data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
          space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue),
        let buffer = context.data
      else { return nil }
      context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
      remapToThemeInk(buffer, pixelCount: width * height, palette: palette)
      guard let remapped = context.makeImage() else { return nil }

      let pngData = NSMutableData()
      guard let destination = CGImageDestinationCreateWithData(pngData, UTType.png.identifier as CFString, 1, nil)
      else { return nil }
      CGImageDestinationAddImage(destination, remapped, nil)
      guard CGImageDestinationFinalize(destination) else { return nil }
      let scale = CGFloat(maxDimension / Double(max(width, height)))
      return CoreTextAdaptedImage(pngData: pngData as Data, scale: max(1, scale))
    }

    private static func isDarkLineArt(_ cgImage: CGImage) -> Bool {
      let width = cgImage.width
      let height = cgImage.height
      guard
        let context = CGContext(
          data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
          space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue),
        let buffer = context.data
      else { return false }
      context.draw(cgImage, in: CGRect(x: 0, y: 0, width: width, height: height))
      let pixels = buffer.bindMemory(to: UInt8.self, capacity: width * height * 4)

      let total = width * height
      var transparent = 0
      var opaque = 0
      var dark = 0
      var chromatic = 0
      for index in stride(from: 0, to: total * 4, by: 4) {
        let alpha = Int(pixels[index + 3])
        if alpha < 40 {
          transparent += 1
          continue
        }
        opaque += 1
        // Undo premultiplication before measuring luma and chroma.
        let red = min(255, Int(pixels[index]) * 255 / alpha)
        let green = min(255, Int(pixels[index + 1]) * 255 / alpha)
        let blue = min(255, Int(pixels[index + 2]) * 255 / alpha)
        let luma = 0.299 * Double(red) + 0.587 * Double(green) + 0.114 * Double(blue)
        if luma < 96 { dark += 1 }
        if max(red, green, blue) - min(red, green, blue) > 32 { chromatic += 1 }
      }
      guard total > 0, opaque > 0 else { return false }
      return Double(transparent) / Double(total) > 0.3
        && Double(dark) / Double(opaque) >= 0.6
        && Double(chromatic) / Double(opaque) <= 0.1
    }

    /// Maps each pixel's luminance from ink (dark marks) to paper (light fills),
    /// preserving alpha so outlined white-filled art keeps its interior detail.
    private static func remapToThemeInk(_ buffer: UnsafeMutableRawPointer, pixelCount: Int, palette: Palette) {
      let pixels = buffer.bindMemory(to: UInt8.self, capacity: pixelCount * 4)
      for index in stride(from: 0, to: pixelCount * 4, by: 4) {
        let alphaByte = pixels[index + 3]
        guard alphaByte > 0 else { continue }
        let alpha = Double(alphaByte) / 255
        let red = min(1, Double(pixels[index]) / 255 / alpha)
        let green = min(1, Double(pixels[index + 1]) / 255 / alpha)
        let blue = min(1, Double(pixels[index + 2]) / 255 / alpha)
        let luma = 0.299 * red + 0.587 * green + 0.114 * blue
        let outR = palette.ink.red * (1 - luma) + palette.paper.red * luma
        let outG = palette.ink.green * (1 - luma) + palette.paper.green * luma
        let outB = palette.ink.blue * (1 - luma) + palette.paper.blue * luma
        pixels[index] = UInt8((outR * alpha * 255).rounded())
        pixels[index + 1] = UInt8((outG * alpha * 255).rounded())
        pixels[index + 2] = UInt8((outB * alpha * 255).rounded())
      }
    }

    // MARK: - Color math

    private static func contrastRatio(foreground: Double, background: Double) -> Double {
      let lighter = max(foreground, background)
      let darker = min(foreground, background)
      return (lighter + 0.05) / (darker + 0.05)
    }

    private static func relativeLuminance(red: Double, green: Double, blue: Double) -> Double {
      func linear(_ channel: Double) -> Double {
        channel <= 0.03928 ? channel / 12.92 : pow((channel + 0.055) / 1.055, 2.4)
      }
      return 0.2126 * linear(red) + 0.7152 * linear(green) + 0.0722 * linear(blue)
    }

    private static func rgbToHSL(red: Double, green: Double, blue: Double) -> (
      hue: Double, saturation: Double, lightness: Double
    ) {
      let maxChannel = max(red, green, blue)
      let minChannel = min(red, green, blue)
      let lightness = (maxChannel + minChannel) / 2
      let delta = maxChannel - minChannel
      guard delta > 0 else { return (0, 0, lightness) }
      let saturation = lightness > 0.5 ? delta / (2 - maxChannel - minChannel) : delta / (maxChannel + minChannel)
      let hue: Double
      if maxChannel == red {
        hue = ((green - blue) / delta + (green < blue ? 6 : 0)) / 6
      } else if maxChannel == green {
        hue = ((blue - red) / delta + 2) / 6
      } else {
        hue = ((red - green) / delta + 4) / 6
      }
      return (hue, saturation, lightness)
    }

    private static func hslToRGB(
      hue: Double,
      saturation: Double,
      lightness: Double
    ) -> (red: Double, green: Double, blue: Double) {
      guard saturation > 0 else { return (lightness, lightness, lightness) }
      let q = lightness < 0.5 ? lightness * (1 + saturation) : lightness + saturation - lightness * saturation
      let p = 2 * lightness - q
      func channel(_ t: Double) -> Double {
        var t = t
        if t < 0 { t += 1 }
        if t > 1 { t -= 1 }
        if t < 1.0 / 6.0 { return p + (q - p) * 6 * t }
        if t < 1.0 / 2.0 { return q }
        if t < 2.0 / 3.0 { return p + (q - p) * (2.0 / 3.0 - t) * 6 }
        return p
      }
      return (channel(hue + 1.0 / 3.0), channel(hue), channel(hue - 1.0 / 3.0))
    }
  }
#endif
