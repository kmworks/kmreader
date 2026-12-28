import Foundation

struct EpubPageLanding {
  let chapterIndex: Int
  let pageIndex: Int
  let layout: EpubPageLayout
  let navigationID: UUID
  var origin: EpubPositionOrigin = .layout
  var anchorWasFound = true
  var resolvedAnchor: EpubContentAnchor? = nil
  /// False when `layout.pageCount` is a logical/virtual count rather than a
  /// fully measured layout, so it is never persisted to `page-counts.json`.
  var persistsPageCount = true
}
