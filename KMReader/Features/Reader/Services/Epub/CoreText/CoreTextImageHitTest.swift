#if os(iOS)
  import UIKit
  import YueduCoreText

  /// Hit-tests the CoreText display list for the image under a long-press.
  ///
  /// Display items carry page-canvas-local rects (document-local for continuous
  /// mode), so the host only has to convert the touch into the same coordinate
  /// space it already uses for link hit-testing. Painted CSS backgrounds draw but
  /// never hit-test, matching `LinkInteractionRegionSet`.
  @MainActor
  enum CoreTextImageHitTest {
    static func imageTarget(
      in displayList: DisplayList,
      at point: CGPoint,
      chapterIndex: Int,
      chapterURL: URL,
      rootURL: URL,
      mediaTypesByRelativePath: [String: String]
    ) -> EpubImageTarget? {
      var best: (target: EpubImageTarget, area: CGFloat)?
      for item in displayList.items {
        guard case .image(let image) = item, !image.isBackgroundPaint else { continue }
        let rect = image.rect.rawValue
        guard rect.contains(point) else { continue }
        guard let target = EpubImageTargetResolver.target(
          forSource: image.source,
          alt: image.alt,
          chapterIndex: chapterIndex,
          chapterURL: chapterURL,
          rootURL: rootURL,
          mediaTypesByRelativePath: mediaTypesByRelativePath
        ) else { continue }
        // Overlapping images resolve to the smallest painted rect, so an inline
        // image wins over a larger block-level illustration underneath it.
        let area = rect.width * rect.height
        if best == nil || area < best!.area {
          best = (target, area)
        }
      }
      return best?.target
    }
  }
#endif
