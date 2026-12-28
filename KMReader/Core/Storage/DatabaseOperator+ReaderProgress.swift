import GRDB

extension DatabaseOperator {
  func openReadingPosition(instanceId: String, bookId: String) throws -> ReaderOpeningPosition {
    try reconcileReadStatus(instanceId: instanceId)
    let progress = try read { db -> ReadProgress? in
      let record = try fetchBookRecord(db: db, id: bookId, instanceId: instanceId)
      if let progress = record?.readProgress { return progress }
      let queued = try queuedPositions(db: db, instanceId: instanceId, bookIds: [bookId])
      return queued[bookId]?.readProgress(pageCount: record?.mediaPagesCount)
    }
    let visit = ReaderProgressVisit(instanceId: instanceId, bookId: bookId)
    return ReaderOpeningPosition(source: ReaderProgressSource(visit: visit), progress: progress)
  }

  /// A catalog row can be evicted independently of either upload queue.
  func queuedPositions(db: Database, instanceId: String, bookIds: [String]) throws -> [String: PendingProgress] {
    var positions: [String: PendingProgress] = [:]
    for chunk in Self.chunkedSQLValues(bookIds, chunkSize: Self.recordFetchChunkSize) {
      var sql = "SELECT * FROM pending_progress WHERE instance_id = ?"
      var arguments: StatementArguments = [instanceId]
      Self.appendSQLInFilter(column: "book_id", values: chunk, sql: &sql, arguments: &arguments)
      for item in try PendingProgress.fetchAll(db, sql: sql, arguments: arguments) {
        positions[item.bookId] = item
      }
      for item in try heldEpubPositions(db: db, instanceId: instanceId, bookIds: chunk) {
        if let queued = positions[item.bookId], queued.createdAt > item.createdAt { continue }
        positions[item.bookId] = item
      }
    }
    return positions
  }

  /// A completed request must not delete a newer position queued during its await.
  func finishPendingProgress(_ item: PendingProgressSummary, result: ProgressUploadResult) throws {
    let receipt = try write { db -> (removed: Bool, seriesId: String?) in
      guard let pending = try PendingProgress.fetchOne(db, key: item.id),
        pending.createdAt == item.createdAt, pending.page == item.page,
        pending.completed == item.completed, pending.progressionData == item.progressionData
      else { return (false, nil) }
      try pending.delete(db)
      guard result == .uploaded else { return (true, nil) }
      let seriesId = try String.fetchOne(
        db,
        sql: "SELECT series_id FROM komga_books WHERE instance_id = ? AND book_id = ?",
        arguments: [item.instanceId, item.bookId])
      return (true, seriesId)
    }
    if result == .uploaded, receipt.removed {
      progressChanged(instanceId: item.instanceId, bookId: item.bookId, seriesId: receipt.seriesId)
    }
  }
}
