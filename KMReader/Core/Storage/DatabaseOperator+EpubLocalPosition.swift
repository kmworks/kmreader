import Foundation
import GRDB

extension DatabaseOperator {
  func fetchLocalEpubProgression(instanceId: String, bookId: String) throws -> R2Progression? {
    try read { db in
      guard
        let data = try Data.fetchOne(
          db,
          sql: "SELECT progression FROM epub_local_positions WHERE instance_id = ? AND book_id = ?",
          arguments: [instanceId, bookId])
      else { return nil }
      return try R2ProgressionCodec.makeDecoder().decode(R2Progression.self, from: data)
    }
  }

  /// The device position and its upload intent become durable in one transaction.
  /// Remote refreshes only update the book's separate progression cache.
  func saveLocalEpubProgression(
    source: ReaderProgressSource, progression: R2Progression,
    page: Int, mode: ProgressPersistenceMode
  ) throws -> Bool {
    try reconcileReadStatus(instanceId: source.instanceId)
    guard source.isCurrent else { return false }
    let instanceId = source.instanceId
    let bookId = source.bookId
    let id = CompositeID.generate(instanceId: instanceId, id: bookId)
    let data = try R2ProgressionCodec.makeEncoder().encode(progression)
    let result = try write { db -> (seriesId: String?, deferred: DeferredEpubProgress?)? in
      let record = try fetchBookRecord(db: db, id: bookId, instanceId: instanceId)
      let modified = try Date.fetchOne(
        db,
        sql: "SELECT modified FROM epub_local_positions WHERE instance_id = ? AND book_id = ?",
        arguments: [instanceId, bookId])
      if let modified, modified > progression.modified { return nil }
      try db.execute(
        sql: """
          INSERT INTO epub_local_positions (instance_id, book_id, progression, modified, page, needs_upload)
          VALUES (?, ?, ?, ?, ?, ?)
          ON CONFLICT(instance_id, book_id) DO UPDATE SET
            progression = excluded.progression, modified = excluded.modified,
            page = excluded.page, needs_upload = excluded.needs_upload
          """, arguments: [instanceId, bookId, data, progression.modified, page, mode == .deferred])
      let previousProgress = record?.readProgress
      var projection: ReadProgress?
      if var book = record {
        let previous = book.readStatus
        book.updateReadProgress(
          ReadProgress(
            progression: progression, pageCount: book.mediaPagesCount, fallbackPage: page,
            created: previousProgress?.created))
        try save(book, db: db)
        projection = book.readProgress
        let current = book.readStatus
        if previous != current {
          try updateSeriesReadingCounts(
            db: db, seriesId: book.seriesId, instanceId: instanceId,
            oldStatus: previous, newStatus: current)
        }
      }
      if mode == .synced {
        let pending = PendingProgress(
          instanceId: instanceId, bookId: bookId,
          page: page, completed: false, progressionData: data, createdAt: progression.modified)
        try save(pending, db: db)
      } else if mode == .deferred {
        // A held position replaces the previous upload intent.
        try PendingProgress.deleteOne(db, key: id)
      }
      let deferred =
        mode == .deferred
        ? DeferredEpubProgress(
          source: source, replacing: previousProgress, with: projection, pending: deferredEpubProgress[id])
        : nil
      return (record?.seriesId, deferred)
    }
    guard let result else { return false }
    progressChanged(instanceId: instanceId, bookId: bookId, seriesId: result.seriesId, deferred: result.deferred)
    return true
  }

  func heldEpubPositions(db: Database, instanceId: String, bookIds: [String] = []) throws -> [PendingProgress] {
    var sql = """
      SELECT book_id, progression, modified, page FROM epub_local_positions
      WHERE instance_id = ? AND needs_upload = 1
      """
    var arguments: StatementArguments = [instanceId]
    Self.appendSQLInFilter(column: "book_id", values: bookIds, sql: &sql, arguments: &arguments)
    return try Row.fetchAll(db, sql: sql, arguments: arguments).map { row in
      PendingProgress(
        instanceId: instanceId, bookId: row["book_id"], page: row["page"], completed: false,
        progressionData: row["progression"], createdAt: row["modified"])
    }
  }

  func releaseLocalEpubProgression(source: ReaderProgressSource) throws -> Bool {
    try reconcileReadStatus(instanceId: source.instanceId)
    guard source.isOpen, !Task.isCancelled else { return false }
    let id = CompositeID.generate(instanceId: source.instanceId, id: source.bookId)
    if let owner = deferredEpubProgress[id]?.source, owner !== source, owner.isOpen { return false }
    let released = try write { db in
      guard let held = try heldEpubPositions(db: db, instanceId: source.instanceId, bookIds: [source.bookId]).first
      else { return false }
      try release(held, db: db)
      return true
    }
    endDeferredEpubProgress(id: id)
    return released
  }

  /// A finished book has no resume prompt on the next open. Only replay it
  /// once no reader can still offer a choice for that book.
  @discardableResult
  func recoverCompletedEpubProgress(instanceId: String) throws -> Bool {
    try reconcileReadStatus(instanceId: instanceId)
    let released = try write { db in
      let completed = try heldEpubPositions(db: db, instanceId: instanceId).filter {
        !ReaderProgressVisit.hasOpenVisit(instanceId: instanceId, bookId: $0.bookId)
          && $0.readProgress(pageCount: nil).completed
      }
      for item in completed { try release(item, db: db) }
      return completed.map(\.id)
    }
    for id in released { endDeferredEpubProgress(id: id) }
    return !released.isEmpty
  }

  private func release(_ held: PendingProgress, db: Database) throws {
    try save(held, db: db)
    try db.execute(
      sql: "UPDATE epub_local_positions SET needs_upload = 0 WHERE instance_id = ? AND book_id = ?",
      arguments: [held.instanceId, held.bookId])
  }
}
