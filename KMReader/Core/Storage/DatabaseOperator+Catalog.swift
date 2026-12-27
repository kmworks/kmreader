import Foundation
import GRDB

extension DatabaseOperator {
  /// Validation and the entire write run without an actor suspension.
  func applyCatalog(books: [Book] = [], series: [Series] = [], from snapshot: CatalogSnapshot) throws {
    try validate(snapshot)
    guard !books.isEmpty || !series.isEmpty else { return }
    try write { db in
      if !books.isEmpty { try mergeBooks(books, instanceId: snapshot.instanceId, db: db) }
      if !series.isEmpty { try mergeSeries(series, instanceId: snapshot.instanceId, db: db) }
    }
  }

  func finishReadingProgressScan(_ date: Date?, from snapshot: CatalogSnapshot) throws {
    try validate(snapshot)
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
      readProgress: book.readProgress,
      isUnavailable: book.deleted,
      oneshot: book.oneshot,
      seriesTitle: book.seriesTitle
    )
  }

  private func mergeBooks(_ books: [Book], instanceId: String, db: Database) throws {
    let existingBooks = try fetchBooksByIds(db: db, ids: books.map(\.id), instanceId: instanceId)
    let existingById = Dictionary(uniqueKeysWithValues: existingBooks.map { ($0.bookId, $0) })
    let queuedDates: [String: Date]
    if books.count == 1, let id = books.first?.id {
      let date = try progressQueuedAt(db: db, instanceId: instanceId, bookId: id)
      queuedDates = date.map { [id: $0] } ?? [:]
    } else {
      queuedDates = try fetchProgressQueueDates(db: db, instanceId: instanceId)
    }

    for book in books {
      var record =
        existingById[book.id]
        ?? makeBook(book, instanceId: instanceId)
      applyBook(dto: book, to: &record, progressQueuedAt: queuedDates[book.id])
      try save(record, db: db)
    }
  }

  func applyReadingProgress(_ books: [Book], from snapshot: CatalogSnapshot) throws {
    try validate(snapshot)
    let instanceId = snapshot.instanceId
    try write { db in
      let queuedDates = try fetchProgressQueueDates(db: db, instanceId: instanceId)
      for book in books {
        let compositeId = CompositeID.generate(instanceId: instanceId, id: book.id)
        if var existing = try KomgaBook.fetchOne(db, key: compositeId) {
          let oldSeriesId = existing.seriesId
          let oldStatus = readingStatus(
            progressCompleted: existing.progressCompleted,
            progressPage: existing.progressPage
          )
          if acceptsServerProgress(book.readProgress, queuedAt: queuedDates[book.id]) {
            existing.updateReadProgress(book.readProgress)
          }
          if existing.seriesId != book.seriesId { existing.seriesId = book.seriesId }
          if existing.libraryId != book.libraryId { existing.libraryId = book.libraryId }
          if existing.seriesTitle != book.seriesTitle { existing.seriesTitle = book.seriesTitle }
          try save(existing, db: db)
          let newStatus = readingStatus(
            progressCompleted: existing.progressCompleted,
            progressPage: existing.progressPage
          )
          if oldSeriesId == existing.seriesId {
            try updateSeriesReadingCounts(
              db: db,
              seriesId: existing.seriesId,
              instanceId: instanceId,
              oldStatus: oldStatus,
              newStatus: newStatus
            )
          } else {
            try updateSeriesReadingCounts(
              db: db,
              seriesId: oldSeriesId,
              instanceId: instanceId,
              oldStatus: oldStatus,
              newStatus: -1
            )
            try updateSeriesReadingCounts(
              db: db,
              seriesId: existing.seriesId,
              instanceId: instanceId,
              oldStatus: -1,
              newStatus: newStatus
            )
          }
        } else {
          let newBook = makeBook(book, instanceId: instanceId)
          try save(newBook, db: db)
        }
      }
    }
  }

  private func mergeSeries(_ seriesList: [Series], instanceId: String, db: Database) throws {
    let existingSeries = try fetchSeriesByIds(db: db, ids: seriesList.map(\.id), instanceId: instanceId)
    let existingById = Dictionary(uniqueKeysWithValues: existingSeries.map { ($0.seriesId, $0) })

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
      try save(record, db: db)
    }
  }

}
