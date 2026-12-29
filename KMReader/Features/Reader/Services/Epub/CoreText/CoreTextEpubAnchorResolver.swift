#if os(iOS) || os(macOS)
  import Foundation
  import YueduCoreText

  enum CoreTextEpubAnchorResolver {
    /// Where an anchor points in a chapter's source text.
    enum Target: Equatable {
      /// A search match: an exact rendered range to highlight.
      case text(NSRange)
      /// A fragment id: a source offset that may sit in collapsed whitespace, on a
      /// picture, or past the chapter's last character.
      case offset(Int)

      var sourceOffset: Int {
        switch self {
        case .text(let range): return range.location
        case .offset(let offset): return offset
        }
      }

      var highlightRange: NSRange? {
        if case .text(let range) = self { return range }
        return nil
      }
    }

    static func target(for anchor: EpubContentAnchor, sourceText: String, anchors: [String: Int]) -> Target? {
      switch anchor {
      case .text(let location):
        return EpubSearchText.resolve(location, in: sourceText).map(Target.text)
      case .fragment(let fragment):
        guard let offset = anchors[fragment.removingPercentEncoding ?? fragment] else { return nil }
        return .offset(offset)
      }
    }

    /// The page showing an anchor, plus the highlight range for search matches.
    static func resolve(
      _ anchor: EpubContentAnchor,
      sourceText: String,
      anchors: [String: Int],
      in pages: [DisplayList]
    ) -> (page: Int, highlight: NSRange?)? {
      guard let target = target(for: anchor, sourceText: sourceText, anchors: anchors) else { return nil }
      let resolvedPage: Int?
      switch target {
      case .text(let range):
        resolvedPage = page(for: range, in: pages)
      case .offset(let offset):
        resolvedPage = page(forFragmentOffset: offset, in: pages)
      }
      guard let resolvedPage else { return nil }
      return (resolvedPage, target.highlightRange)
    }

    static func page(for range: NSRange, in pages: [DisplayList]) -> Int? {
      pages.firstIndex { !$0.selectionRects(for: range).isEmpty }
    }

    /// The page drawing `offset`, else the page with the next rendered text or picture
    /// (an anchor in collapsed whitespace), else the last page with content (an anchor
    /// at the chapter's end).
    static func page(forFragmentOffset offset: Int, in pages: [DisplayList]) -> Int? {
      if let page = page(drawing: offset, in: pages) { return page }
      var lastContentPage: Int?
      for (index, page) in pages.enumerated() {
        let ranges = sourceRanges(on: page)
        guard !ranges.isEmpty else { continue }
        lastContentPage = index
        if ranges.contains(where: { $0.location >= offset }) { return index }
      }
      return lastContentPage
    }

    /// Exact geometry of the rendered text or foreground picture containing `offset`.
    static func exactContentRect(at offset: Int, in displayList: DisplayList) -> CGRect? {
      for item in displayList.items {
        guard let (range, rect) = contentGeometry(of: item), NSLocationInRange(offset, range) else { continue }
        return rect
      }
      return nil
    }

    /// Geometry of the rendered content at `offset`, else the next rendered text or
    /// picture, else the last one. Mirrors `page(forFragmentOffset:in:)` for scroll documents.
    static func contentRect(forFragmentOffset offset: Int, in displayList: DisplayList) -> CGRect? {
      if let exact = exactContentRect(at: offset, in: displayList) { return exact }
      var next: (location: Int, rect: CGRect)?
      var last: (end: Int, rect: CGRect)?
      for item in displayList.items {
        guard let (range, rect) = contentGeometry(of: item) else { continue }
        if range.location >= offset {
          if next == nil || range.location < next!.location { next = (range.location, rect) }
        } else if last == nil || NSMaxRange(range) > last!.end {
          last = (NSMaxRange(range), rect)
        }
      }
      return next?.rect ?? last?.rect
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
      page.items.compactMap { contentGeometry(of: $0)?.0 }
    }

    private static func contentGeometry(of item: DisplayItem) -> (NSRange, CGRect)? {
      switch item {
      case .text(let text) where text.sourceRange.length > 0:
        return (text.sourceRange, text.rect.rawValue)
      case .image(let image) where !image.isBackgroundPaint && image.sourceRange.length > 0:
        return (image.sourceRange, image.rect.rawValue)
      default:
        return nil
      }
    }
  }
#endif
