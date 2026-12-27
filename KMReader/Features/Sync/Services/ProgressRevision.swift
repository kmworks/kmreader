/// Local progress and acknowledgements outlive the pending row. A catalog
/// request only needs the clock value from before it started fetching.
nonisolated struct ProgressRevision {
  private(set) var current: UInt64 = 0
  private var books: [String: UInt64] = [:]
  private var series: [String: UInt64] = [:]

  private var unknownParent: UInt64 = 0
  private var summaries: [String: ContinuousClock.Instant] = [:]

  mutating func recordSeriesRead(_ ids: [String], from snapshot: CatalogSnapshot) {
    for id in ids where accepts(seriesId: id, from: snapshot) {
      summaries[id] = snapshot.started
    }
  }

  mutating func advance(bookId: String, seriesId: String?) {
    current += 1
    books[bookId] = current
    if let seriesId {
      series[seriesId] = current
    } else {
      // The catalog row was evicted. Any outstanding summary could include this book.
      unknownParent = current
    }
  }

  func accepts(bookId: String, from snapshot: CatalogSnapshot) -> Bool {
    (books[bookId] ?? 0) <= snapshot.progressRevision
  }

  func accepts(seriesId: String, from snapshot: CatalogSnapshot) -> Bool {
    guard max(unknownParent, series[seriesId] ?? 0) <= snapshot.progressRevision else { return false }
    return summaries[seriesId].map { $0 <= snapshot.started } ?? true
  }
}
