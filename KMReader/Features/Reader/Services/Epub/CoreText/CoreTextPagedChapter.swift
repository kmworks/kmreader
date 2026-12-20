#if os(iOS)
  import Foundation
  import YueduCoreText

  /// Fully measured pages of one chapter, built off the main thread.
  nonisolated struct CoreTextPagedChapter {
    let sourceText: String
    let anchorOffsets: [String: Int]
    let pages: [DisplayList]
    let linkRegions: [LinkInteractionRegionSet]
  }
#endif
