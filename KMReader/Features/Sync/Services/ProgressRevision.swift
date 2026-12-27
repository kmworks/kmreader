/// Local progress and acknowledgements outlive the pending row. A catalog
/// request only needs the clock value from before it started fetching.
nonisolated struct ProgressRevision {
  private(set) var current: UInt64 = 0
  private var books: [String: UInt64] = [:]
  private var series: [String: UInt64] = [:]

  mutating func advance(bookId: String, seriesId: String?) {
    current += 1
    books[bookId] = current
    if let seriesId { series[seriesId] = current }
  }

  func accepts(bookId: String, from snapshot: CatalogSnapshot) -> Bool {
    (books[bookId] ?? 0) <= snapshot.progressRevision
  }

  func accepts(seriesId: String, from snapshot: CatalogSnapshot) -> Bool {
    (series[seriesId] ?? 0) <= snapshot.progressRevision
  }
}
