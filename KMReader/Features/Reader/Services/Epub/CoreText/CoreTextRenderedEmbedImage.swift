#if os(iOS)
  import UIKit

  /// Sendable snapshot of one host-drawn MathML or vector SVG element, keyed by
  /// `BrowserExternalRenderRequest.sourceKey` and decoded on demand by layout.
  nonisolated struct CoreTextRenderedEmbedImage: Sendable {
    let pngData: Data
    let scale: CGFloat
    /// Depth below the surrounding text baseline, in points (`UIImage.size` units).
    let baselineOffsetFromBottom: CGFloat?

    func makeImage() -> UIImage? {
      guard let image = UIImage(data: pngData, scale: scale) else { return nil }
      guard let baselineOffsetFromBottom, baselineOffsetFromBottom > 0 else { return image }
      return image.withBaselineOffset(fromBottom: baselineOffsetFromBottom)
    }
  }
#endif
