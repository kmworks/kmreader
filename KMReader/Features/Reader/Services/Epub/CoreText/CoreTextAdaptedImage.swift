#if os(iOS)
  import UIKit

  /// A dark-theme-adapted line-art image prepared once per chapter, stored as
  /// `Sendable` PNG bytes so the layout's `@Sendable` image loader can share it
  /// across actors without mutable shared state.
  nonisolated struct CoreTextAdaptedImage: Sendable {
    let pngData: Data
    let scale: CGFloat

    func makeImage() -> UIImage? {
      // Orientation is baked into the pixels during adaptation.
      UIImage(data: pngData, scale: scale)
    }
  }
#endif
