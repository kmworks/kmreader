#if os(iOS)
  import UIKit
  import YueduCoreText

  /// Hit-tests the CoreText display list for the image under a touch.
  ///
  /// Display items carry page-canvas-local rects (document-local for continuous
  /// mode), the same space `LinkInteractionRegionSet` uses, so hosts pass the
  /// touch converted into their content view. Painted CSS backgrounds draw but
  /// never hit-test.
  @MainActor
  enum CoreTextImageHitTest {
    static func hit(
      in displayList: DisplayList,
      at point: CGPoint,
      chapterIndex: Int,
      chapterURL: URL,
      rootURL: URL
    ) -> EpubImageHit? {
      var best: (hit: EpubImageHit, area: CGFloat)?
      for item in displayList.items {
        guard case .image(let image) = item, !image.isBackgroundPaint else { continue }
        let rect = image.rect.rawValue
        guard rect.width > 0, rect.height > 0, rect.contains(point) else { continue }
        guard
          let target = EpubImageTargetResolver.target(
            forSource: image.source,
            alt: image.alt,
            chapterIndex: chapterIndex,
            chapterURL: chapterURL,
            rootURL: rootURL
          )
        else { continue }
        // Overlapping images resolve to the smallest painted rect, so an inline
        // image wins over a larger block-level illustration underneath it.
        let area = rect.width * rect.height
        if area < (best?.area ?? .greatestFiniteMagnitude) {
          best = (EpubImageHit(target: target, rect: rect), area)
        }
      }
      return best?.hit
    }
  }
#endif
