import GRDB

/// The series owns its total. Unread books are the remainder after overlaying local writes.
nonisolated struct SeriesReadingCounts: Equatable {
  var read: Int
  var inProgress: Int

  init(read: Int = 0, inProgress: Int = 0) {
    self.read = read
    self.inProgress = inProgress
  }

  init(_ series: KomgaSeries) {
    self.init(read: series.booksReadCount, inProgress: series.booksInProgressCount)
  }

  mutating func add(_ status: ReadStatus, count: Int = 1) {
    switch status {
    case .read: read += count
    case .inProgress: inProgress += count
    case .unread: break
    }
  }

  func apply(to series: inout KomgaSeries) {
    let total = max(0, series.booksCount)
    series.booksReadCount = min(max(0, read), total)
    series.booksInProgressCount = min(max(0, inProgress), total - series.booksReadCount)
    series.booksUnreadCount = total - series.booksReadCount - series.booksInProgressCount
  }
}

extension DatabaseOperator {
  func pendingSeriesProgress(db: Database, instanceId: String) throws -> [String: [String: ReadStatus]] {
    let rows = try Row.fetchAll(
      db,
      sql: """
        SELECT series_id, book_id, progress_completed, progress_page FROM komga_books
        WHERE instance_id = ? AND is_unavailable = 0 AND book_id IN (
          SELECT book_id FROM pending_progress WHERE instance_id = ?
          UNION ALL SELECT book_id FROM epub_local_positions WHERE instance_id = ? AND needs_upload = 1
        )
        """, arguments: [instanceId, instanceId, instanceId])
    var result: [String: [String: ReadStatus]] = [:]
    for row in rows {
      let completed: Bool? = row["progress_completed"]
      let page: Int? = row["progress_page"]
      result[row["series_id"], default: [:]][row["book_id"]] = ReadStatus(completed: completed, page: page)
    }
    return result
  }

  func seriesForProgressRefresh(_ ids: Set<String>, from snapshot: CatalogSnapshot) throws -> (
    libraries: [String: String], pending: Set<String>
  ) {
    try validate(snapshot)
    let instanceId = snapshot.instanceId
    return try read { db in
      var libraries: [String: String] = [:]
      for chunk in Self.chunkedSQLValues(Array(ids), chunkSize: Self.recordFetchChunkSize) {
        var sql = "SELECT series_id, library_id FROM komga_series WHERE instance_id = ? AND is_unavailable = 0"
        var arguments: StatementArguments = [instanceId]
        Self.appendSQLInFilter(column: "series_id", values: chunk, sql: &sql, arguments: &arguments)
        for row in try Row.fetchAll(db, sql: sql, arguments: arguments) {
          libraries[row["series_id"]] = row["library_id"]
        }
      }
      let pending = try pendingSeriesProgress(db: db, instanceId: instanceId)
      return (libraries, Set(libraries.keys).intersection(pending.keys))
    }
  }

  // A full scan also supplies the rows used by offline policies. Compare
  // their effective states inside the count transaction, including any page
  // whose local override disappeared while a later page was loading.
  private func validateCatalogMembers(
    _ members: SeriesMembership, pending: [String: [String: ReadStatus]], instanceId: String, db: Database
  ) throws {
    guard case .catalog = members.scope else { return }
    let ids = members.statuses.values.flatMap { $0.keys } + members.unavailable
    for chunk in Self.chunkedSQLValues(ids, chunkSize: Self.recordFetchChunkSize) {
      var sql = """
        SELECT series_id, book_id, is_unavailable, progress_completed, progress_page
        FROM komga_books WHERE instance_id = ?
        """
      var arguments: StatementArguments = [instanceId]
      Self.appendSQLInFilter(column: "book_id", values: chunk, sql: &sql, arguments: &arguments)
      let rows = try Row.fetchAll(db, sql: sql, arguments: arguments)
      guard rows.count == chunk.count else { throw CatalogSnapshot.Invalidated() }
      for row in rows {
        let id: String = row["book_id"]
        let seriesId: String = row["series_id"]
        let unavailable: Bool = row["is_unavailable"]
        if unavailable {
          guard members.unavailable.contains(id) else { throw CatalogSnapshot.Invalidated() }
          continue
        }
        let status = ReadStatus(completed: row["progress_completed"], page: row["progress_page"])
        guard let remote = members.statuses[seriesId]?[id], status == (pending[seriesId]?[id] ?? remote)
        else { throw CatalogSnapshot.Invalidated() }
      }
    }
  }

  /// An accepted projection settles the scan even when no observer needs a notification.
  func applySeriesProgress(
    _ members: SeriesMembership, from snapshot: CatalogSnapshot
  ) throws -> (accepted: Set<String>, changed: Set<String>) {
    try validate(snapshot)
    let instanceId = snapshot.instanceId
    let ids = members.statuses.keys.filter {
      catalogRevisions[instanceId]?.acceptsCounts(seriesId: $0, from: snapshot) != false
    }
    let result = try write { db in
      let pending = try pendingSeriesProgress(db: db, instanceId: instanceId)
      try validateCatalogMembers(members, pending: pending, instanceId: instanceId, db: db)
      var accepted = Set<String>()
      var changed = Set<String>()
      for var series in try fetchSeriesByIds(db: db, ids: ids, instanceId: instanceId) {
        let id = series.seriesId
        guard let counts = members.readingCounts(seriesId: id, pending: pending[id] ?? [:]) else { continue }
        accepted.insert(id)
        let previous = SeriesReadingCounts(series)
        counts.apply(to: &series)
        guard previous != SeriesReadingCounts(series) else { continue }
        try save(series, db: db)
        changed.insert(id)
      }
      return (accepted: accepted, changed: changed)
    }
    recordCatalogRead(counts: result.accepted, from: snapshot)
    return result
  }
}
