#if os(iOS) || os(macOS)
  import CoreGraphics
  import Foundation
  import YueduCoreTextTypography

  /// Sendable snapshot of one host-drawn MathML or vector SVG element, keyed by
  /// `BrowserExternalRenderRequest.sourceKey` and decoded on demand by layout.
  nonisolated struct CoreTextRenderedEmbedImage: Sendable {
    let pngData: Data
    let scale: CGFloat
    /// Depth below the surrounding text baseline, in points (applied on iOS only;
    /// YueduCoreText reads no baseline offset from AppKit images).
    let baselineOffsetFromBottom: CGFloat?

    func makeImage() -> PlatformImage? {
      guard let image = CoreTextPlatform.image(pngData: pngData, scale: scale) else { return nil }
      return CoreTextPlatform.applyingBaselineOffset(baselineOffsetFromBottom, to: image)
    }
  }
#endif
