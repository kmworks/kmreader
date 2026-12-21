#if os(iOS) || os(macOS)
  import CoreGraphics
  import Foundation
  import YueduCoreTextTypography

  /// A dark-theme-adapted line-art image prepared once per chapter, stored as
  /// `Sendable` PNG bytes so the layout's `@Sendable` image loader can share it
  /// across actors without mutable shared state.
  nonisolated struct CoreTextAdaptedImage: Sendable {
    let pngData: Data
    let scale: CGFloat

    func makeImage() -> PlatformImage? {
      // Orientation is baked into the pixels during adaptation.
      CoreTextPlatform.image(pngData: pngData, scale: scale)
    }
  }
#endif
