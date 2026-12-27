import Foundation
import GRDB

extension DatabaseOperator {
  func seriesIds(forBooks ids: [String], instanceId: String) throws -> Set<String> {
    try read { db in
      try Set(fetchBooksByIds(db: db, ids: ids, instanceId: instanceId).map(\.seriesId))
    }
  }

  func setLocalSeriesReadStatus(seriesId: String, completed: Bool) throws {
    let instanceId = LocalInstance.instanceId
    let ids = try read { db in
      try String.fetchAll(
        db, sql: "SELECT book_id FROM komga_books WHERE instance_id = ? AND series_id = ?",
        arguments: [instanceId, seriesId])
    }
    try setLocalReadStatus(.series(seriesId, bookIds: Set(ids)), completed: completed)
  }

  func setLocalReadStatus(_ target: ReadStatusTarget, completed: Bool) throws {
    try projectReadStatus(target, completed: completed, instanceId: LocalInstance.instanceId)
    ReaderProgressVisit.retire(instanceId: LocalInstance.instanceId, bookIds: target.bookIds)
  }

  func projectReadStatus(_ target: ReadStatusTarget, completed: Bool, instanceId: String) throws {
    let members = target.bookIds
    try write { db in
      let ids = Array(members)
      let books = try fetchBooksByIds(db: db, ids: ids, instanceId: instanceId)
      for chunk in Self.chunkedSQLValues(ids, chunkSize: Self.recordFetchChunkSize) {
        let keys = chunk.map { CompositeID.generate(instanceId: instanceId, id: $0) }
        try PendingProgress.deleteAll(db, keys: keys)
        var filter = "DELETE FROM epub_local_positions WHERE instance_id = ?"
        var arguments: StatementArguments = [instanceId]
        Self.appendSQLInFilter(column: "book_id", values: chunk, sql: &filter, arguments: &arguments)
        try db.execute(sql: filter, arguments: arguments)
      }

      let now = Date()
      for var book in books {
        let oldStatus = book.readStatus
        if !completed || oldStatus != .read {
          let progress =
            completed
            ? ReadProgress(
              page: max(1, book.mediaPagesCount), completed: true, readDate: now,
              created: book.readProgress?.created ?? now, lastModified: now) : nil
          book.updateReadProgress(progress)
        }
        book.epubProgressionRaw = nil
        try save(book, db: db)
        if case .book = target {
          try updateSeriesReadingCounts(
            db: db, seriesId: book.seriesId, instanceId: instanceId,
            oldStatus: oldStatus, newStatus: completed ? .read : .unread)
        }
      }
      if case .series(let seriesId, _) = target,
        var series = try fetchSeriesRecord(db: db, id: seriesId, instanceId: instanceId)
      {
        series.booksReadCount = completed ? series.booksCount : 0
        series.booksUnreadCount = completed ? 0 : series.booksCount
        series.booksInProgressCount = 0
        try save(series, db: db)
      }
    }
    for id in members {
      endDeferredEpubProgress(id: CompositeID.generate(instanceId: instanceId, id: id))
    }
  }
}
