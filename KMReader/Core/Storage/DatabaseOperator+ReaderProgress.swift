import GRDB

extension DatabaseOperator {
  func openReadingPosition(instanceId: String, bookId: String) throws -> ReaderOpeningPosition {
    try reconcileReadStatus(instanceId: instanceId)
    let progress = try read { db in
      try fetchBookRecord(db: db, id: bookId, instanceId: instanceId)?.readProgress
    }
    let visit = ReaderProgressVisit(instanceId: instanceId, bookId: bookId)
    return ReaderOpeningPosition(source: ReaderProgressSource(visit: visit), progress: progress)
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
