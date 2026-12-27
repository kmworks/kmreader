import Foundation
import GRDB

extension DatabaseOperator {
  /// Validation and the entire write run without an actor suspension.
  func applyCatalog(books: [Book] = [], series: [Series] = [], from snapshot: CatalogSnapshot) throws {
    try validate(snapshot)
    guard !books.isEmpty || !series.isEmpty else { return }
    try write { db in
      if !books.isEmpty { _ = try mergeBooks(books, from: snapshot, db: db) }
      if !series.isEmpty { try mergeSeries(series, from: snapshot, db: db) }
    }
  }

  func finishReadingProgressScan(_ date: Date?, deferred: Set<String>, from snapshot: CatalogSnapshot) throws {
    try validate(snapshot)
    if !deferred.isEmpty {
      let queued = try read { db in try fetchProgressQueueDates(db: db, instanceId: snapshot.instanceId) }
      // A queue entry disappeared during the scan. Restart with a fresh snapshot
      // so a rejected upload cannot leave the server position behind the marker.
      guard deferred.isSubset(of: queued.keys) else { throw CatalogSnapshot.Invalidated() }
      return
    }
    if let date { AppConfig.setRecentlyReadRecordTime(date, instanceId: snapshot.instanceId) }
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

  func applyReadingProgress(_ books: [Book], from snapshot: CatalogSnapshot) throws -> Set<String> {
    try validate(snapshot)
    return try write { db in try mergeBooks(books, from: snapshot, db: db) }
  }

  private func mergeBooks(_ books: [Book], from snapshot: CatalogSnapshot, db: Database) throws -> Set<String> {
    let instanceId = snapshot.instanceId
    let existingBooks = try fetchBooksByIds(db: db, ids: books.map(\.id), instanceId: instanceId)
    let existingById = Dictionary(uniqueKeysWithValues: existingBooks.map { ($0.bookId, $0) })
    let queuedDates: [String: Date]
    if books.count == 1, let id = books.first?.id {
      let date = try progressQueuedAt(db: db, instanceId: instanceId, bookId: id)
      queuedDates = date.map { [id: $0] } ?? [:]
    } else {
      queuedDates = try fetchProgressQueueDates(db: db, instanceId: instanceId)
    }

    var deferred = Set<String>()
    var changedSeries = Set<String>()
    var changes: [String: SeriesReadingCounts] = [:]
    for book in books {
      let previous = existingById[book.id]
      var record = previous ?? makeBook(book, instanceId: instanceId)
      applyBook(dto: book, to: &record)
      if acceptsServerProgress(book, from: snapshot, queuedAt: queuedDates[book.id]) {
        record.updateReadProgress(book.readProgress)
      } else {
        deferred.insert(book.id)
      }
      try save(record, db: db)
      let id = record.seriesId
      guard let previous, previous.seriesId == id, previous.isUnavailable == record.isUnavailable else {
        changedSeries.insert(id)
        if let previous { changedSeries.insert(previous.seriesId) }
        continue
      }
      let old = readingStatus(progressCompleted: previous.progressCompleted, progressPage: previous.progressPage)
      let new = readingStatus(progressCompleted: record.progressCompleted, progressPage: record.progressPage)
      if !record.isUnavailable, old != new {
        changedSeries.insert(id)
        changes[id, default: SeriesReadingCounts()].add(status: old, count: -1)
        changes[id, default: SeriesReadingCounts()].add(status: new, count: 1)
      }
    }

    let parents = try fetchSeriesByIds(db: db, ids: Array(changedSeries), instanceId: instanceId)
    let known = try cachedReadingCounts(db: db, instanceId: instanceId, seriesIds: Set(parents.map(\.seriesId)))
    for var series in parents {
      let id = series.seriesId
      var counts = SeriesReadingCounts(series)
      if let delta = changes[id] {
        counts.read += delta.read
        counts.inProgress += delta.inProgress
        counts.unread += delta.unread
      }
      counts.apply(to: &series, known: known[id] ?? SeriesReadingCounts())
      try save(series, db: db)
    }
    return deferred
  }

  private func mergeSeries(_ seriesList: [Series], from snapshot: CatalogSnapshot, db: Database) throws {
    let instanceId = snapshot.instanceId
    let existingSeries = try fetchSeriesByIds(db: db, ids: seriesList.map(\.id), instanceId: instanceId)
    let existingById = Dictionary(uniqueKeysWithValues: existingSeries.map { ($0.seriesId, $0) })

    let pendingSeries = try Set(
      String.fetchAll(
        db,
        sql: """
          SELECT DISTINCT series_id FROM komga_books WHERE instance_id = ? AND book_id IN (
            SELECT book_id FROM pending_progress WHERE instance_id = ?
            UNION ALL SELECT book_id FROM epub_local_positions WHERE instance_id = ? AND needs_upload = 1
          )
          """, arguments: [instanceId, instanceId, instanceId]))
    let protected = Set(
      seriesList.map(\.id).filter {
        pendingSeries.contains($0) || progressRevisions[instanceId]?.accepts(seriesId: $0, from: snapshot) == false
      })
    let known = try cachedReadingCounts(db: db, instanceId: instanceId, seriesIds: protected)
    for series in seriesList {
      var record =
        existingById[series.id]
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
      let remote = SeriesReadingCounts(
        read: series.booksReadCount, inProgress: series.booksInProgressCount, unread: series.booksUnreadCount)
      if protected.contains(series.id) {
        let baseline = existingById[series.id].flatMap {
          $0.booksCount == series.booksCount ? SeriesReadingCounts($0) : nil
        }
        (baseline ?? remote).apply(to: &record, known: known[series.id] ?? SeriesReadingCounts())
      } else {
        remote.apply(to: &record, known: SeriesReadingCounts())
      }
      try save(record, db: db)
    }
  }

}
