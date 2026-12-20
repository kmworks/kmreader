#if os(iOS)
  import CoreGraphics
  import Foundation

  /// Logical pages for incrementally laid-out scrolled chapters, evenly spaced
  /// over the chapter's source UTF-16 offsets instead of its partly estimated
  /// height, so persisted chapter fractions and restores stay stable while
  /// offscreen geometry refines. `pageIndex(forSourceOffset:)` is the exact
  /// inverse of `sourceOffset(for:)`.
  nonisolated struct CoreTextViewportPagination {
    let sourceLength: Int
    let charactersPerPage: Int

    init(sourceLength: Int, viewportSize: CGSize, rootFontSize: CGFloat = 16) {
      self.sourceLength = max(1, sourceLength)
      let columns = max(1, viewportSize.width / rootFontSize)
      let lines = max(1, viewportSize.height / (rootFontSize * 1.5))
      charactersPerPage = max(200, Int(columns * lines * 1.5))
    }

    var pageCount: Int {
      max(1, (sourceLength + charactersPerPage - 1) / charactersPerPage)
    }

    /// First source offset of `pageIndex`; page `i` covers `[i * L / P, (i + 1) * L / P)`.
    func sourceOffset(for pageIndex: Int) -> Int {
      guard pageCount > 1 else { return 0 }
      let index = max(0, min(pageCount - 1, pageIndex))
      return Int((Int64(index) * Int64(sourceLength)) / Int64(pageCount))
    }

    /// Logical page covering `offset`, the exact inverse of `sourceOffset(for:)`
    /// whenever `pageCount <= sourceLength`.
    func pageIndex(forSourceOffset offset: Int) -> Int {
      let clamped = max(0, min(sourceLength, offset))
      guard clamped < sourceLength else { return pageCount - 1 }
      let page = ((Int64(clamped) + 1) * Int64(pageCount) - 1) / Int64(sourceLength)
      return max(0, min(pageCount - 1, Int(page)))
    }
  }
#endif
