#if os(iOS)
  import UIKit
  import YueduCoreText

  /// Adapts publisher colors and transparent dark line art to dark reader themes
  /// so CoreText keeps readable colored spans and line drawings instead of
  /// flattening every color or losing black-on-black artwork.
  nonisolated enum CoreTextDarkModeAdapter {
    struct InkColor: Sendable, Equatable {
      let red: Double
      let green: Double
      let blue: Double

      init?(hex: String) {
        var trimmed = hex.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.hasPrefix("#") { trimmed.removeFirst() }
        guard trimmed.count == 6, let value = Int(trimmed, radix: 16) else { return nil }
        red = Double((value >> 16) & 0xFF) / 255.0
        green = Double((value >> 8) & 0xFF) / 255.0
        blue = Double(value & 0xFF) / 255.0
      }

      var uiColor: UIColor {
        UIColor(red: red, green: green, blue: blue, alpha: 1)
      }
    }

    private struct RGB: Hashable {
      let red: Double
      let green: Double
      let blue: Double
    }

    /// WCAG AA contrast floor for normal text.
    private static let minimumContrastRatio = 4.5
    /// Below this channel spread a color reads as neutral ink and takes the theme's text color.
    private static let neutralChromaThreshold = 0.12

    // MARK: - Text colors

    /// Rewrites low-contrast publisher text colors in place: readable colors stay,
    /// dark neutral text takes the theme ink, and dark chromatic text is lightened
    /// just enough to meet contrast while keeping its hue.
    static func adaptForegroundColors(
      in attributed: NSMutableAttributedString,
      themeInk: InkColor,
      themeBackground: InkColor
    ) {
      let fullRange = NSRange(location: 0, length: attributed.length)
      guard fullRange.length > 0 else { return }
      let backgroundLuminance = relativeLuminance(
        red: themeBackground.red, green: themeBackground.green, blue: themeBackground.blue)
      var cache: [RGB: UIColor?] = [:]

      attributed.enumerateAttribute(.foregroundColor, in: fullRange) { value, range, _ in
        guard let color = value as? UIColor else { return }
        var red: CGFloat = 0
        var green: CGFloat = 0
        var blue: CGFloat = 0
        var alpha: CGFloat = 0
        guard color.getRed(&red, green: &green, blue: &blue, alpha: &alpha), alpha > 0 else { return }
        let key = RGB(red: Double(red), green: Double(green), blue: Double(blue))
        let replacement: UIColor?
        if let cached = cache[key] {
          replacement = cached
        } else {
          replacement = adaptedColor(
            red: key.red, green: key.green, blue: key.blue,
            backgroundLuminance: backgroundLuminance, themeInk: themeInk)
          cache[key] = replacement
        }
        guard let replacement else { return }
        attributed.addAttribute(.foregroundColor, value: replacement, range: range)
        attributed.addAttribute(BrowserTextAttributes.preservedForeground, value: true, range: range)
      }
    }

    private static func adaptedColor(
      red: Double,
      green: Double,
      blue: Double,
      backgroundLuminance: Double,
      themeInk: InkColor
    ) -> UIColor? {
      if contrastRatio(
        foreground: relativeLuminance(red: red, green: green, blue: blue), background: backgroundLuminance)
        >= minimumContrastRatio
      {
        return nil
      }
      let chroma = max(red, green, blue) - min(red, green, blue)
      if chroma < neutralChromaThreshold {
        return themeInk.uiColor
      }
      let hsl = rgbToHSL(red: red, green: green, blue: blue)
      var low = hsl.lightness
      var high = 1.0
      if contrastRatio(
        foreground: relativeLuminance(hsl: (hsl.hue, hsl.saturation, high)),
        background: backgroundLuminance
      ) < minimumContrastRatio {
        return themeInk.uiColor
      }
      for _ in 0..<20 {
        let mid = (low + high) / 2
        let luminance = relativeLuminance(hsl: (hsl.hue, hsl.saturation, mid))
        if contrastRatio(foreground: luminance, background: backgroundLuminance) >= minimumContrastRatio {
          high = mid
        } else {
          low = mid
        }
      }
      let rgb = hslToRGB(hue: hsl.hue, saturation: hsl.saturation, lightness: high)
      return UIColor(red: rgb.red, green: rgb.green, blue: rgb.blue, alpha: 1)
    }

    // MARK: - Transparent dark line art

    /// Tints mostly transparent, mostly dark, nearly colorless images (ornaments,
    /// title lettering, inline formulas, line diagrams) to the theme ink so they
    /// stay visible on dark paper. Opaque or colorful illustrations are untouched.
    static func adaptLineArtImage(_ image: UIImage, ink: InkColor) -> UIImage {
      guard let cgImage = image.cgImage, hasAlpha(cgImage.alphaInfo), isDarkLineArt(cgImage) else {
        return image
      }
      let width = cgImage.width
      let height = cgImage.height
      guard let context = makeRGBAContext(width: width, height: height) else { return image }
      let rect = CGRect(x: 0, y: 0, width: width, height: height)
      context.draw(cgImage, in: rect)
      context.setBlendMode(.sourceIn)
      context.setFillColor(ink.uiColor.cgColor)
      context.fill(rect)
      guard let tinted = context.makeImage() else { return image }
      return UIImage(cgImage: tinted, scale: image.scale, orientation: image.imageOrientation)
    }

    private static func hasAlpha(_ info: CGImageAlphaInfo) -> Bool {
      switch info {
      case .first, .last, .premultipliedFirst, .premultipliedLast, .alphaOnly:
        return true
      default:
        return false
      }
    }

    private static func isDarkLineArt(_ cgImage: CGImage) -> Bool {
      let scale = min(1.0, 96.0 / Double(max(cgImage.width, cgImage.height)))
      let width = max(1, Int((Double(cgImage.width) * scale).rounded()))
      let height = max(1, Int((Double(cgImage.height) * scale).rounded()))
      guard let context = makeRGBAContext(width: width, height: height),
        let data = context.data
      else { return false }
      context.interpolationQuality = .medium
      context.draw(cgImage, in: CGRect(x: 0, y: 0, width: width, height: height))

      let pixels = data.bindMemory(to: UInt8.self, capacity: width * height * 4)
      let total = width * height
      var transparent = 0
      var opaque = 0
      var dark = 0
      var chromatic = 0
      for index in 0..<total {
        let base = index * 4
        let alpha = Int(pixels[base + 3])
        if alpha < 40 {
          transparent += 1
          continue
        }
        opaque += 1
        // Undo premultiplication before measuring luma and chroma.
        let red = min(255, Int(pixels[base]) * 255 / alpha)
        let green = min(255, Int(pixels[base + 1]) * 255 / alpha)
        let blue = min(255, Int(pixels[base + 2]) * 255 / alpha)
        let luma = 0.299 * Double(red) + 0.587 * Double(green) + 0.114 * Double(blue)
        if luma < 96 { dark += 1 }
        if max(red, green, blue) - min(red, green, blue) > 32 { chromatic += 1 }
      }
      guard total > 0, opaque > 0 else { return false }
      return Double(transparent) / Double(total) > 0.3
        && Double(dark) / Double(opaque) >= 0.6
        && Double(chromatic) / Double(opaque) <= 0.1
    }

    private static func makeRGBAContext(width: Int, height: Int) -> CGContext? {
      CGContext(
        data: nil,
        width: width,
        height: height,
        bitsPerComponent: 8,
        bytesPerRow: width * 4,
        space: CGColorSpaceCreateDeviceRGB(),
        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
      )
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

    private static func relativeLuminance(hsl: (hue: Double, saturation: Double, lightness: Double)) -> Double {
      let rgb = hslToRGB(hue: hsl.hue, saturation: hsl.saturation, lightness: hsl.lightness)
      return relativeLuminance(red: rgb.red, green: rgb.green, blue: rgb.blue)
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

    private static func hslToRGB(hue: Double, saturation: Double, lightness: Double) -> RGB {
      guard saturation > 0 else { return RGB(red: lightness, green: lightness, blue: lightness) }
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
      return RGB(red: channel(hue + 1.0 / 3.0), green: channel(hue), blue: channel(hue - 1.0 / 3.0))
    }
  }
#endif
