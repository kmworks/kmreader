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
  }
#endif
