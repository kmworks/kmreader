#if os(iOS) || os(macOS)
  import CoreText
  import Foundation
  import ImageIO
  import YueduCoreText
  import YueduCoreTextTypography

  #if os(iOS)
    import UIKit
  #elseif os(macOS)
    import AppKit
  #endif

  /// Bridges the few UIKit/AppKit spelling differences in KMReader's CoreText
  /// services so the same pipeline builds for iOS and macOS. YueduCoreText's
  /// `Platform*` aliases cover the type names themselves.
  nonisolated enum CoreTextPlatform {
    static func font(from ctFont: CTFont) -> PlatformFont {
      #if os(iOS)
        return ctFont as UIFont
      #elseif os(macOS)
        return ctFont as NSFont
      #endif
    }

    static func font(named name: String, size: CGFloat) -> PlatformFont? {
      #if os(iOS)
        return UIFont(name: name, size: size)
      #elseif os(macOS)
        return NSFont(name: name, size: size)
      #endif
    }

    static func systemFont(size: CGFloat, weight: PlatformFont.Weight) -> PlatformFont {
      .systemFont(ofSize: size, weight: weight)
    }

    static func monospacedFont(size: CGFloat, weight: PlatformFont.Weight) -> PlatformFont {
      .monospacedSystemFont(ofSize: size, weight: weight)
    }

    static func resized(_ font: PlatformFont, to size: CGFloat) -> PlatformFont {
      #if os(iOS)
        return font.withSize(size)
      #elseif os(macOS)
        return PlatformFont.resolving(font.fontDescriptor, size: size)
      #endif
    }

    /// Decodes image data with `size` in pixels (matching `UIImage(data:)` at scale 1,
    /// which YueduCoreText treats as the intrinsic CSS pixel size).
    static func decodedImage(data: Data) -> PlatformImage? {
      #if os(iOS)
        return UIImage(data: data)
      #elseif os(macOS)
        guard let image = NSImage(data: data) else { return nil }
        if let pixelSize = pixelSize(of: data) {
          image.size = pixelSize
        }
        return image
      #endif
    }

    static func image(pngData: Data, scale: CGFloat) -> PlatformImage? {
      #if os(iOS)
        return UIImage(data: pngData, scale: scale)
      #elseif os(macOS)
        guard let image = NSImage(data: pngData) else { return nil }
        let pixels = pixelSize(of: pngData) ?? image.size
        let divisor = max(scale, 0.01)
        image.size = CGSize(width: pixels.width / divisor, height: pixels.height / divisor)
        return image
      #endif
    }

    static func pngData(of image: PlatformImage) -> Data? {
      #if os(iOS)
        return image.pngData()
      #elseif os(macOS)
        guard let cgImage = image.cgImage(forProposedRect: nil, context: nil, hints: nil) else { return nil }
        return NSBitmapImageRep(cgImage: cgImage).representation(using: .png, properties: [:])
      #endif
    }

    static func pixelSize(of image: PlatformImage) -> CGSize {
      #if os(iOS)
        guard let cgImage = image.cgImage else { return image.size }
        return CGSize(width: cgImage.width, height: cgImage.height)
      #elseif os(macOS)
        if let cgImage = image.cgImage(forProposedRect: nil, context: nil, hints: nil) {
          return CGSize(width: cgImage.width, height: cgImage.height)
        }
        return image.size
      #endif
    }

    /// Inline formula baseline offsets are a UIKit `UIImage` feature; YueduCoreText
    /// reads none on AppKit, so macOS returns the image unchanged.
    static func applyingBaselineOffset(_ offset: CGFloat?, to image: PlatformImage) -> PlatformImage {
      #if os(iOS)
        guard let offset, offset > 0 else { return image }
        return image.withBaselineOffset(fromBottom: offset)
      #elseif os(macOS)
        return image
      #endif
    }

    static func rgba(of color: PlatformColor) -> (red: Double, green: Double, blue: Double, alpha: Double)? {
      guard let rgba = color.platformRGBA() else { return nil }
      return (Double(rgba.red), Double(rgba.green), Double(rgba.blue), Double(rgba.alpha))
    }

    #if os(macOS)
      private static func pixelSize(of data: Data) -> CGSize? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
          let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
          let width = (properties[kCGImagePropertyPixelWidth] as? NSNumber)?.doubleValue,
          let height = (properties[kCGImagePropertyPixelHeight] as? NSNumber)?.doubleValue
        else { return nil }
        // Match `UIImage(data:)`: EXIF orientations 5–8 swap the display axes.
        let orientation = (properties[kCGImagePropertyOrientation] as? NSNumber)?.intValue ?? 1
        return (5...8).contains(orientation)
          ? CGSize(width: height, height: width) : CGSize(width: width, height: height)
      }
    #endif
  }

  #if os(macOS)
    extension ReaderTheme {
      var platformBackgroundColor: PlatformColor { NSColor(hex: backgroundColorHex) ?? .white }
      var platformTextColor: PlatformColor { NSColor(hex: textColorHex) ?? .black }
    }
  #else
    extension ReaderTheme {
      var platformBackgroundColor: PlatformColor { uiColorBackground }
      var platformTextColor: PlatformColor { uiColorText }
    }
  #endif
#endif
