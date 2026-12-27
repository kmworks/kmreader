import Foundation

/// One order per instance. Local changes take effect immediately. A remote
/// read claims its place in that order only after its transaction commits.
nonisolated struct CatalogRevision {
  let id = UUID()
  private var order: UInt64 = 0
  private var invalidatedThrough: UInt64 = 0
  private var bookReads: [String: UInt64] = [:]
  private var locatorReads: [String: (order: UInt64, progress: ReadProgress?)] = [:]
  private var bookChanges: [String: UInt64] = [:]
  private var metadata: [String: UInt64] = [:]
  private var counts: [String: UInt64] = [:]
  private var unknownParent: UInt64 = 0

  mutating func snapshot(session: InstanceSession) -> CatalogSnapshot {
    CatalogSnapshot(session: session, revision: id, order: nextOrder())
  }

  // A manual request invalidates scans, but the ordering of individual
  // book changes and locator writes survives across unrelated requests.
  mutating func invalidateScans() {
    invalidatedThrough = order
  }

  func validateScan(_ snapshot: CatalogSnapshot) throws {
    guard snapshot.order > invalidatedThrough else { throw CatalogSnapshot.Invalidated() }
  }

  private mutating func nextOrder() -> UInt64 {
    order += 1
    return order
  }

  mutating func advance(bookId: String, seriesId: String?) {
    let change = nextOrder()
    bookChanges[bookId] = change
    if let seriesId {
      counts[seriesId] = change
    } else {
      // An evicted book could belong to any outstanding summary.
      unknownParent = change
    }
  }

  mutating func record(
    bookIds: [String], seriesIds: [String], countIds: Set<String>, from snapshot: CatalogSnapshot
  ) {
    for id in bookIds { bookReads[id] = max(bookReads[id] ?? 0, snapshot.order) }
    for id in seriesIds { metadata[id] = max(metadata[id] ?? 0, snapshot.order) }
    for id in countIds { counts[id] = max(counts[id] ?? 0, snapshot.order) }
  }

  func acceptsMetadata(bookId: String, from snapshot: CatalogSnapshot) -> Bool {
    (bookReads[bookId] ?? 0) <= snapshot.order
  }

  func acceptsProgress(bookId: String, from snapshot: CatalogSnapshot) -> Bool {
    acceptsMetadata(bookId: bookId, from: snapshot) && !hasLocalChange(bookId: bookId, since: snapshot)
  }

  mutating func recordLocator(bookId: String, progress: ReadProgress?, from snapshot: CatalogSnapshot) {
    locatorReads[bookId] = (snapshot.order, progress)
  }

  func hasLocalChange(bookId: String, since snapshot: CatalogSnapshot) -> Bool {
    (bookChanges[bookId] ?? 0) > snapshot.order
  }

  func newerLocatorRead(bookId: String, than snapshot: CatalogSnapshot) -> (order: UInt64, progress: ReadProgress?)? {
    guard let read = locatorReads[bookId], read.order > snapshot.order else { return nil }
    return read
  }

  func acceptsMetadata(seriesId: String, from snapshot: CatalogSnapshot) -> Bool {
    (metadata[seriesId] ?? 0) <= snapshot.order
  }

  func acceptsCounts(seriesId: String, from snapshot: CatalogSnapshot) -> Bool {
    acceptsMetadata(seriesId: seriesId, from: snapshot)
      && max(unknownParent, counts[seriesId] ?? 0) <= snapshot.order
  }
}
