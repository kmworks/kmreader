import Foundation
import GRDB

extension DatabaseOperator {
  /// Validation and the entire write run without an actor suspension.
  func applyCatalog(
    books: [Book], series: [Series], from snapshot: CatalogSnapshot,
    members: [String: [String: ReadStatus]]
  ) throws -> Set<String> {
    try validate(snapshot)
    guard !books.isEmpty || !series.isEmpty else { return [] }
    return try write { db in
      var changed = Set<String>()
      let deferred = try mergeBooks(books, from: snapshot, changed: &changed, db: db)
      try mergeSeries(series, changed: changed, members: members, from: snapshot, db: db)
      return deferred
    }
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

  private func mergeBooks(
    _ books: [Book], from snapshot: CatalogSnapshot, changed: inout Set<String>, db: Database
  ) throws -> Set<String> {
    guard !books.isEmpty else { return [] }
    let instanceId = snapshot.instanceId
    let ids = books.map(\.id)
    let existingBooks = try fetchBooksByIds(db: db, ids: ids, instanceId: instanceId)
    let existingById = Dictionary(existingBooks.map { ($0.bookId, $0) }, uniquingKeysWith: { first, _ in first })
    let queued = try queuedPositions(db: db, instanceId: instanceId, bookIds: ids)

    var deferred = Set<String>()
    for book in books {
      let previous = existingById[book.id]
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
        deferred.insert(book.id)
      }
      try save(record, db: db)
      let old = previous.map { readingStatus(progressCompleted: $0.progressCompleted, progressPage: $0.progressPage) }
      let new = readingStatus(progressCompleted: record.progressCompleted, progressPage: record.progressPage)
      if let previous, previous.seriesId != record.seriesId || previous.isUnavailable != record.isUnavailable {
        changed.insert(previous.seriesId)
        changed.insert(record.seriesId)
      } else if !record.isUnavailable, old != new {
        changed.insert(record.seriesId)
      }
    }
    return deferred
  }

  private func mergeSeries(
    _ seriesList: [Series], changed: Set<String>, members: [String: [String: ReadStatus]],
    from snapshot: CatalogSnapshot, db: Database
  ) throws {
    let instanceId = snapshot.instanceId
    let ids = changed.union(seriesList.map(\.id))
    guard !ids.isEmpty else { return }
    let existing = try fetchSeriesByIds(db: db, ids: Array(ids), instanceId: instanceId)
    var parents = Dictionary(uniqueKeysWithValues: existing.map { ($0.seriesId, $0) })
    let summaries = Dictionary(seriesList.map { ($0.id, $0) }, uniquingKeysWith: { _, last in last })
    let pendingSeries = try Set(
      String.fetchAll(
        db,
        sql: """
          SELECT DISTINCT series_id FROM komga_books WHERE instance_id = ? AND book_id IN (
            SELECT book_id FROM pending_progress WHERE instance_id = ?
            UNION ALL SELECT book_id FROM epub_local_positions WHERE instance_id = ? AND needs_upload = 1
          )
          """, arguments: [instanceId, instanceId, instanceId]))
    for series in seriesList {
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
      parents[series.id] = record
    }

    let projected = Set(
      parents.keys.filter {
        summaries[$0] == nil || pendingSeries.contains($0)
          || progressRevisions[instanceId]?.accepts(seriesId: $0, from: snapshot) == false
      })
    let known = try cachedReadingCounts(db: db, instanceId: instanceId, seriesIds: projected)
    let partial = projected.filter { id in
      (known[id]?.total ?? 0) < (parents[id]?.booksCount ?? 0)
    }
    let missing = partial.subtracting(members.keys)
    guard missing.isEmpty else { throw CatalogSnapshot.MissingSeriesProgress(seriesIds: missing) }

    let local = try cachedBookIds(db: db, instanceId: instanceId, seriesIds: partial)
    for (id, var record) in parents {
      if projected.contains(id) {
        let cached = known[id] ?? SeriesReadingCounts()
        // During pagination, the cache can still include books removed from this series.
        var counts = cached.total > record.booksCount ? SeriesReadingCounts(record) : cached
        if partial.contains(id), let remote = members[id] {
          for (bookId, status) in remote where local[id]?.contains(bookId) != true {
            switch status {
            case .read: counts.read += 1
            case .inProgress: counts.inProgress += 1
            case .unread: break
            }
          }
        }
        counts.apply(to: &record, known: cached)
      } else if let dto = summaries[id] {
        SeriesReadingCounts(
          read: dto.booksReadCount, inProgress: dto.booksInProgressCount, unread: dto.booksUnreadCount
        ).apply(to: &record, known: SeriesReadingCounts())
      }
      try save(record, db: db)
    }
  }

}
