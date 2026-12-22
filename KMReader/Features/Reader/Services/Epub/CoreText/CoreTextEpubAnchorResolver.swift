#if os(iOS) || os(macOS)
  import Foundation
  import YueduCoreText

  enum CoreTextEpubAnchorResolver {
    static func range(for anchor: EpubContentAnchor, sourceText: String, anchors: [String: Int]) -> NSRange? {
      switch anchor {
      case .text(let location):
        return EpubSearchText.resolve(location, in: sourceText)
      case .fragment(let fragment):
        guard let offset = anchors[fragment.removingPercentEncoding ?? fragment] else { return nil }
        return NSRange(location: offset, length: offset < (sourceText as NSString).length ? 1 : 0)
      }
    }

    static func page(for range: NSRange, in pages: [DisplayList]) -> Int? {
      pages.firstIndex { !$0.selectionRects(for: range).isEmpty }
    }

    /// Source character that holds the reader's place on a page: the one already
    /// held while the page still draws it, else the first one on the page.
    static func placeOffset(keeping offset: Int?, on page: DisplayList) -> Int? {
      let ranges = sourceRanges(on: page)
      if let offset, ranges.contains(where: { NSLocationInRange(offset, $0) }) { return offset }
      return ranges.map(\.location).min()
    }

    static func page(drawing offset: Int, in pages: [DisplayList]) -> Int? {
      pages.firstIndex { page in
        sourceRanges(on: page).contains { NSLocationInRange(offset, $0) }
      }
    }

    private static func sourceRanges(on page: DisplayList) -> [NSRange] {
      page.items.compactMap { item in
        switch item {
        case .text(let text) where text.sourceRange.length > 0: text.sourceRange
        case .image(let image) where !image.isBackgroundPaint: image.sourceRange
        default: nil
        }
      }
    }
  }
#endif
