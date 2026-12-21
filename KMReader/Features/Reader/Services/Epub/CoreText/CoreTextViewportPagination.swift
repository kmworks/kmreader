#if os(iOS) || os(macOS)
  import CoreGraphics
  import Foundation

  /// Logical pages for incrementally laid-out scrolled chapters, evenly spaced
  /// over the chapter's source UTF-16 offsets (pictures weighted as half a page)
  /// instead of its partly estimated height, so persisted chapter fractions and
  /// restores stay stable while offscreen geometry refines.
  /// `pageIndex(forSourceOffset:)` is the exact inverse of `sourceOffset(for:)`.
  nonisolated struct CoreTextViewportPagination {
    let sourceLength: Int
    /// Strictly ascending first source offset of every logical page; starts at 0.
    let pageStarts: [Int]

    init(
      sourceLength: Int,
      pictureOffsets: [Int] = [],
      viewportSize: CGSize,
      fontScale: Double = 1,
      lineHeight: Double = 1.5,
      rootFontSize: CGFloat = 16
    ) {
      let length = max(1, sourceLength)
      self.sourceLength = length
      let scale = max(0.25, fontScale)
      let columns = max(1, Double(viewportSize.width) / (Double(rootFontSize) * scale))
      let lines = max(1, Double(viewportSize.height) / (Double(rootFontSize) * scale * max(1, lineHeight)))
      let charactersPerPage = max(120, Int(columns * lines * 1.5))
      let pictureWeight = max(1, charactersPerPage / 2)
      let pictures = pictureOffsets.filter { $0 >= 0 && $0 < length }.sorted()
      let weightedLength = length + pictures.count * pictureWeight
      let count = max(1, (weightedLength + charactersPerPage - 1) / charactersPerPage)

      guard count > 1 else {
        pageStarts = [0]
        return
      }

      func weighted(_ offset: Int) -> Int {
        var low = 0
        var high = pictures.count
        while low < high {
          let mid = (low + high) / 2
          if pictures[mid] < offset { low = mid + 1 } else { high = mid }
        }
        return offset + low * pictureWeight
      }

      var starts: [Int] = [0]
      starts.reserveCapacity(count)
      for index in 1..<count {
        let target = (index * weightedLength) / count
        // Each step (1 or 1 + pictureWeight) is smaller than one page, so every
        // page starts at a distinct source offset.
        var low = starts[index - 1]
        var high = length
        while low < high {
          let mid = (low + high) / 2
          if weighted(mid) >= target { high = mid } else { low = mid + 1 }
        }
        starts.append(low)
      }
      pageStarts = starts
    }

    var pageCount: Int { pageStarts.count }

    func sourceOffset(for pageIndex: Int) -> Int {
      pageStarts[max(0, min(pageStarts.count - 1, pageIndex))]
    }

    /// Logical page whose start is at or before `offset`.
    func pageIndex(forSourceOffset offset: Int) -> Int {
      let clamped = max(0, min(sourceLength, offset))
      var low = 0
      var high = pageStarts.count - 1
      while low < high {
        let mid = (low + high + 1) / 2
        if pageStarts[mid] <= clamped { low = mid } else { high = mid - 1 }
      }
      return low
    }
  }
#endif
