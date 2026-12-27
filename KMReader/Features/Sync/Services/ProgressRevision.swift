/// Local writes and receipts invalidate progress only. A newer series response
/// supersedes both fields, while a membership read only supersedes counts.
nonisolated struct ProgressRevision {
  private(set) var current: UInt64 = 0
  private var books: [String: UInt64] = [:]
  private var series: [String: UInt64] = [:]
  private var unknownParent: UInt64 = 0
  private var metadata: [String: ContinuousClock.Instant] = [:]
  private var counts: [String: ContinuousClock.Instant] = [:]

  func acceptsMetadata(seriesId: String, from snapshot: CatalogSnapshot) -> Bool {
    metadata[seriesId].map { $0 <= snapshot.started } ?? true
  }

  mutating func recordMetadata(_ ids: [String], from snapshot: CatalogSnapshot) {
    for id in ids where acceptsMetadata(seriesId: id, from: snapshot) {
      metadata[id] = snapshot.started
    }
  }

  mutating func recordCounts(_ ids: Set<String>, from snapshot: CatalogSnapshot) {
    for id in ids where acceptsCounts(seriesId: id, from: snapshot) {
      counts[id] = snapshot.started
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

  func acceptsCounts(seriesId: String, from snapshot: CatalogSnapshot) -> Bool {
    guard max(unknownParent, series[seriesId] ?? 0) <= snapshot.progressRevision else { return false }
    guard acceptsMetadata(seriesId: seriesId, from: snapshot) else { return false }
    return counts[seriesId].map { $0 <= snapshot.started } ?? true
  }
}
