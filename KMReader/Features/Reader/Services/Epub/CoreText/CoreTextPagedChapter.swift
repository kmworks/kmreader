#if os(iOS) || os(macOS)
  import Foundation
  import YueduCoreText

  /// Fully measured pages of one chapter, built off the main thread.
  nonisolated struct CoreTextPagedChapter {
    let sourceText: String
    let anchorOffsets: [String: Int]
    let writingMode: ReaderWritingMode
    let pages: [DisplayList]
    let linkRegions: [LinkInteractionRegionSet]
  }
#endif
