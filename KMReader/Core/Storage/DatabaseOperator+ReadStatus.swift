import Foundation
import GRDB

extension DatabaseOperator {
  /// Only pre-migration positions whose book was already evicted lack a series.
  func unassignedProgressIds(instanceId: String) throws -> Set<String> {
    try read { db in
      Set(
        try String.fetchAll(
          db,
          sql: """
            SELECT book_id FROM pending_progress WHERE instance_id = ? AND series_id IS NULL
            UNION SELECT book_id FROM epub_local_positions WHERE instance_id = ? AND series_id IS NULL
            """, arguments: [instanceId, instanceId]))
    }
  }

  func setReadStatus(
    _ target: ReadStatusTarget, completed: Bool, instanceId: String,
    legacyMembers: Set<String> = []
  ) throws {
    let members = try write { db in
      let books: [KomgaBook]
      let column: String
      let id: String
      switch target {
      case .book(let bookId):
        column = "book_id"
        id = bookId
        books = try fetchBookRecord(db: db, id: id, instanceId: instanceId).map { [$0] } ?? []
      case .series(let seriesId):
        column = "series_id"
        id = seriesId
        books = try fetchBooks(db: db, instanceId: instanceId, seriesId: id)
      }
      for table in ["pending_progress", "epub_local_positions"] {
        for bookId in legacyMembers {
          try db.execute(
            sql: "DELETE FROM \(table) WHERE instance_id = ? AND book_id = ?",
            arguments: [instanceId, bookId])
        }
        try db.execute(
          sql: "DELETE FROM \(table) WHERE instance_id = ? AND \(column) = ?",
          arguments: [instanceId, id])
      }

      let now = Date()
      for var book in books {
        let oldStatus = readingStatus(progressCompleted: book.progressCompleted, progressPage: book.progressPage)
        let progress =
          completed
          ? ReadProgress(
            page: max(1, book.mediaPagesCount), completed: true, readDate: now,
            created: book.readProgress?.created ?? now, lastModified: now) : nil
        book.updateReadProgress(progress)
        book.epubProgressionRaw = nil
        try save(book, db: db)
        if case .book = target {
          try updateSeriesReadingCounts(
            db: db, seriesId: book.seriesId, instanceId: instanceId,
            oldStatus: oldStatus, newStatus: completed ? 2 : 0)
        }
      }
      if case .series(let seriesId) = target,
        var series = try fetchSeriesRecord(db: db, id: seriesId, instanceId: instanceId)
      {
        series.booksReadCount = completed ? series.booksCount : 0
        series.booksUnreadCount = completed ? 0 : series.booksCount
        series.booksInProgressCount = 0
        try save(series, db: db)
      }
      return Set(books.map(\.bookId)).union(legacyMembers)
    }
    ReaderProgressSource.retire(instanceId: instanceId, target: target, memberIds: members)
  }
}
