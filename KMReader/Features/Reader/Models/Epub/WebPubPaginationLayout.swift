#if os(iOS) || os(macOS)
  import Foundation

  nonisolated enum WebPubPaginationLayout: String, Sendable {
    case horizontal
    case reverseHorizontal
    /// Vertical-rl text: pages run right to left, like `reverseHorizontal`.
    case vertical

    static func resolve(
      language: String?,
      readingProgression: WebPubReadingProgression?,
      forceVertical: Bool = false
    ) -> WebPubPaginationLayout {
      let variant = ReadiumCSSLoader.resolveVariantSubdirectory(
        language: language,
        readingProgression: readingProgression,
        forceVertical: forceVertical
      )
      if variant == "cjk-vertical" {
        return .vertical
      }
      return readingProgression == .rtl ? .reverseHorizontal : .horizontal
    }

    var usesReverseScrollLeft: Bool {
      self != .horizontal
    }

    var reversesHorizontalGestureDirection: Bool {
      self != .horizontal
    }
  }
#endif
