#if os(iOS) || os(macOS)
  import PDFKit

  /// A document whose page order in PDFKit can run against its reading order.
  ///
  /// PDFKit ignores `displaysRTL` in single page continuous mode and always lays pages out
  /// from left to right, so the pages themselves are reversed there. Reading positions go
  /// through `readingIndex(of:)` and `page(atReadingIndex:)`, never PDFKit's own indexes.
  nonisolated final class ReaderPDFDocument: PDFDocument {
    private(set) var isReversed = false

    /// Documents that forbid reordering their pages keep PDFKit's order.
    /// Call it while no view shows the document.
    func setReversed(_ reversed: Bool) {
      guard reversed != isReversed, allowsDocumentAssembly else { return }
      for index in 0..<(pageCount / 2) {
        exchangePage(at: index, withPageAt: pageCount - 1 - index)
      }
      isReversed = reversed
    }

    func readingIndex(of page: PDFPage) -> Int? {
      let index = index(for: page)
      guard (0..<pageCount).contains(index) else { return nil }
      return isReversed ? pageCount - 1 - index : index
    }

    func page(atReadingIndex index: Int) -> PDFPage? {
      guard (0..<pageCount).contains(index) else { return nil }
      return page(at: isReversed ? pageCount - 1 - index : index)
    }
  }
#endif
