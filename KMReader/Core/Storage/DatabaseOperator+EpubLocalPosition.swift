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
    let data = try R2ProgressionCodec.makeEncoder().encode(progression)
    let result = try write { db -> (saved: Bool, seriesId: String?) in
      let record = try fetchBookRecord(db: db, id: bookId, instanceId: instanceId)
      let modified = try Date.fetchOne(
        db,
        sql: "SELECT modified FROM epub_local_positions WHERE instance_id = ? AND book_id = ?",
        arguments: [instanceId, bookId])
      if let modified, modified > progression.modified { return (false, nil) }
      try db.execute(
        sql: """
          INSERT INTO epub_local_positions (instance_id, book_id, progression, modified, page, needs_upload)
          VALUES (?, ?, ?, ?, ?, ?)
          ON CONFLICT(instance_id, book_id) DO UPDATE SET
            progression = excluded.progression, modified = excluded.modified,
            page = excluded.page, needs_upload = excluded.needs_upload
          """, arguments: [instanceId, bookId, data, progression.modified, page, mode == .deferred])
      if var book = record {
        let previous = readingStatus(progressCompleted: book.progressCompleted, progressPage: book.progressPage)
        let fraction = min(max(Double(progression.locator.locations?.totalProgression ?? 0), 0), 1)
        let completed = fraction >= 0.999_999
        let count = max(1, book.mediaPagesCount)
        let resolvedPage = Self.epubPage(
          forTotalProgression: fraction, pageCount: count, completed: completed)
        book.updateReadProgress(
          ReadProgress(
            page: resolvedPage, completed: completed,
            readDate: progression.modified, created: book.readProgress?.created ?? progression.modified,
            lastModified: progression.modified))
        try save(book, db: db)
        let current = readingStatus(progressCompleted: book.progressCompleted, progressPage: book.progressPage)
        if previous != current {
          try updateSeriesReadingCounts(
            db: db, seriesId: book.seriesId, instanceId: instanceId,
            oldStatus: previous, newStatus: current)
        }
      }
      // Only `.synced` queues an upload now. `.deferred` records its intent in
      // `needs_upload` and `releaseLocalEpubProgression` queues it once the remote
      // position is reconciled, so a background sync cannot upload it early.
      if mode == .synced {
        let pending = PendingProgress(
          instanceId: instanceId, bookId: bookId,
          page: page, completed: false, progressionData: data, createdAt: progression.modified)
        try save(pending, db: db)
      }
      return (true, record?.seriesId)
    }
    if result.saved { progressChanged(instanceId: instanceId, bookId: bookId, seriesId: result.seriesId) }
    return result.saved
  }

  /// The 1-based page containing a whole-book fraction; only a finished book is on
  /// its last page. `totalProgression` is a `Float`, so allow half a Float ULP — its
  /// maximum rounding error — before truncating (e.g. `Float(0.7)` times 100 pages
  /// lands just below 70).
  nonisolated static func epubPage(
    forTotalProgression fraction: Double, pageCount: Int, completed: Bool
  ) -> Int {
    let count = max(1, pageCount)
    guard !completed else { return count }
    let tolerance = Double(Float(fraction).ulp) * 0.5 * Double(count)
    return max(1, min(count - 1, Int(fraction * Double(count) + tolerance) + 1))
  }

  /// Releases the persisted held snapshot without changing its reading timestamp.
  func releaseLocalEpubProgression(source: ReaderProgressSource) throws -> Bool {
    let instanceId = source.instanceId
    let bookId = source.bookId
    try reconcileReadStatus(instanceId: instanceId)
    guard source.isCurrent else { return false }
    return try write { db in
      guard
        let row = try Row.fetchOne(
          db,
          sql: """
            SELECT progression, modified, page FROM epub_local_positions
            WHERE instance_id = ? AND book_id = ? AND needs_upload = 1
            """, arguments: [instanceId, bookId])
      else { return false }
      let data: Data = row["progression"]
      let modified: Date = row["modified"]
      let page: Int = row["page"]
      let pending = PendingProgress(
        instanceId: instanceId, bookId: bookId,
        page: page, completed: false, progressionData: data, createdAt: modified)
      try save(pending, db: db)
      try db.execute(
        sql: """
          UPDATE epub_local_positions SET needs_upload = 0 WHERE instance_id = ? AND book_id = ?
          """, arguments: [instanceId, bookId])
      return true
    }
  }

  /// A completed request must not delete a newer position queued during its await.
  func deletePendingProgress(matching item: PendingProgressSummary) throws {
    let result = try write { db -> (deleted: Bool, seriesId: String?) in
      guard let pending = try PendingProgress.fetchOne(db, key: item.id),
        pending.createdAt == item.createdAt, pending.page == item.page,
        pending.completed == item.completed, pending.progressionData == item.progressionData
      else { return (false, nil) }
      let seriesId = try String.fetchOne(
        db,
        sql: "SELECT series_id FROM komga_books WHERE instance_id = ? AND book_id = ?",
        arguments: [item.instanceId, item.bookId])
      try pending.delete(db)
      return (true, seriesId)
    }
    if result.deleted { progressChanged(instanceId: item.instanceId, bookId: item.bookId, seriesId: result.seriesId) }
  }
}
