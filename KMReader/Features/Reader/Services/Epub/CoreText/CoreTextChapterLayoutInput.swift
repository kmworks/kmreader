#if os(iOS) || os(macOS)
  import CoreGraphics
  import Foundation

  /// Value inputs for one reload's CoreText layout pipeline.
  nonisolated struct CoreTextChapterLayoutInput: Sendable {
    let rootURL: URL
    let chapterURL: URL
    let customFontPath: String?
    let preferences: EpubThemePreferences
    let theme: ReaderTheme
    let flowStyle: EpubFlowStyle
    let viewportSize: CGSize
    let publicationLanguage: String?
    let publicationReadingProgression: WebPubReadingProgression?
    let generation: Int
  }
#endif
