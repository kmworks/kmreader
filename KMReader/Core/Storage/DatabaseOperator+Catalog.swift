import Foundation
import GRDB

extension DatabaseOperator {
  /// Validation and the entire write run without an actor suspension.
  func applyCatalog(
    books: [Book], series: [Series], from snapshot: CatalogSnapshot
  ) throws -> (books: CatalogBookMerge, refresh: Set<String>, resolved: Set<String>) {
    try validate(snapshot)
    guard !books.isEmpty || !series.isEmpty else { return (CatalogBookMerge(), [], []) }
    var refresh = Set<String>()
    var resolved = Set<String>()
    let merged = try write { db in
      let result = try mergeBooks(books, from: snapshot, changed: &refresh, db: db)
      try mergeSeries(series, from: snapshot, refresh: &refresh, resolved: &resolved, db: db)
      return result
    }
    recordCatalogRead(books: books.map(\.id), metadata: series.map(\.id), counts: resolved, from: snapshot)
    return (merged, refresh, resolved)
  }

  func finishReadingProgressScan(_ date: Date?, deferred: Set<String>, from snapshot: CatalogSnapshot) throws {
    try validate(snapshot)
    if !deferred.isEmpty {
      let queued = try read { db in
        try queuedPositions(db: db, instanceId: snapshot.instanceId, bookIds: Array(deferred))
      }
      // A queue entry disappeared during the scan. Restart with a fresh snapshot
      // so a rejected upload cannot leave the server position behind the marker.
      guard deferred.isSubset(of: queued.keys) else { throw CatalogSnapshot.Invalidated() }
      return
    }
    if let date { AppConfig.advanceRecentlyReadRecordTime(date, instanceId: snapshot.instanceId) }
  }

  private func makeBook(_ book: Book, instanceId: String) -> KomgaBook {
    KomgaBook(
      id: CompositeID.generate(instanceId: instanceId, id: book.id),
      bookId: book.id,
      seriesId: book.seriesId,
      libraryId: book.libraryId,
      instanceId: instanceId,
      name: book.name,
      url: book.url,
      number: book.number,
      created: book.created,
      lastModified: book.lastModified,
      sizeBytes: book.sizeBytes,
      size: book.size,
      media: book.media,
      metadata: book.metadata,
      readProgress: nil,
      isUnavailable: book.deleted,
      oneshot: book.oneshot,
      seriesTitle: book.seriesTitle
    )
  }

  private func mergeBooks(
    _ books: [Book], from snapshot: CatalogSnapshot, changed: inout Set<String>, db: Database
  ) throws -> CatalogBookMerge {
    var result = CatalogBookMerge()
    guard !books.isEmpty else { return result }
    let instanceId = snapshot.instanceId
    let ids = books.map(\.id)
    let existingBooks = try fetchBooksByIds(db: db, ids: ids, instanceId: instanceId)
    let existingById = Dictionary(existingBooks.map { ($0.bookId, $0) }, uniquingKeysWith: { first, _ in first })
    let queued = try queuedPositions(db: db, instanceId: instanceId, bookIds: ids)

    for book in books {
      let previous = existingById[book.id]
      // A committed unread row is a position too. Do not reconstruct it
      // from an older response, or move the book back to its old parent.
      if catalogRevisions[instanceId]?.acceptsMetadata(bookId: book.id, from: snapshot) == false {
        guard previous != nil else { throw CatalogSnapshot.Invalidated() }
        result.superseded.insert(book.id)
        continue
      }
      var record = previous ?? makeBook(book, instanceId: instanceId)
      applyBook(dto: book, to: &record)
      if acceptsServerProgress(book, from: snapshot, queuedAt: queued[book.id]?.createdAt) {
        record.updateReadProgress(book.readProgress)
      } else {
        // An acknowledgement can remove the last local copy while this
        // request is in flight. Only a fresh read can reconstruct it.
        if record.readProgress == nil {
          guard let position = queued[book.id] else { throw CatalogSnapshot.Invalidated() }
          record.updateReadProgress(position.readProgress(pageCount: record.mediaPagesCount))
        }
        if queued[book.id] != nil {
          result.pending.insert(book.id)
        } else {
          result.superseded.insert(book.id)
        }
      }
      try save(record, db: db)
      let old = previous?.readStatus
      let new = record.readStatus
      if let previous, previous.seriesId != record.seriesId || previous.isUnavailable != record.isUnavailable {
        changed.insert(previous.seriesId)
        changed.insert(record.seriesId)
      } else if !record.isUnavailable, old != new {
        changed.insert(record.seriesId)
      }
    }
    return result
  }

  private func mergeSeries(
    _ seriesList: [Series], from snapshot: CatalogSnapshot, refresh: inout Set<String>, resolved: inout Set<String>,
    db: Database
  ) throws {
    guard !seriesList.isEmpty else { return }
    let instanceId = snapshot.instanceId
    let existing = try fetchSeriesByIds(db: db, ids: seriesList.map(\.id), instanceId: instanceId)
    let parents = Dictionary(uniqueKeysWithValues: existing.map { ($0.seriesId, $0) })
    let pending = try pendingSeriesProgress(db: db, instanceId: instanceId)
    let revision = catalogRevisions[instanceId]
    for series in seriesList {
      guard revision?.acceptsMetadata(seriesId: series.id, from: snapshot) != false else { continue }
      let acceptsCounts = revision?.acceptsCounts(seriesId: series.id, from: snapshot) != false
      if !acceptsCounts && parents[series.id] == nil { throw CatalogSnapshot.Invalidated() }
      var record =
        parents[series.id]
        ?? KomgaSeries(
          id: CompositeID.generate(instanceId: instanceId, id: series.id),
          seriesId: series.id,
          libraryId: series.libraryId,
          instanceId: instanceId,
          name: series.name,
          url: series.url,
          created: series.created,
          lastModified: series.lastModified,
          booksCount: series.booksCount,
          booksReadCount: series.booksReadCount,
          booksUnreadCount: series.booksUnreadCount,
          booksInProgressCount: series.booksInProgressCount,
          metadata: series.metadata,
          booksMetadata: series.booksMetadata,
          isUnavailable: series.deleted,
          oneshot: series.oneshot
        )
      applySeries(dto: series, to: &record)
      if acceptsCounts && pending[series.id] == nil {
        SeriesReadingCounts(read: series.booksReadCount, inProgress: series.booksInProgressCount).apply(to: &record)
        resolved.insert(series.id)
      } else {
        // Keep the last reading counts within the new catalog total until reconciliation.
        SeriesReadingCounts(record).apply(to: &record)
        refresh.insert(series.id)
      }
      try save(record, db: db)
    }
  }
}
