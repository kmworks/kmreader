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

  init(members: [String: ReadStatus], pending: [String: ReadStatus]) {
    self.init()
    for (id, status) in members where pending[id] == nil { add(status) }
    for status in pending.values { add(status) }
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

  func seriesForProgressRefresh(_ ids: Set<String>, from snapshot: CatalogSnapshot) throws -> [String: String] {
    try validate(snapshot)
    let instanceId = snapshot.instanceId
    let current = ids.filter { progressRevisions[instanceId]?.accepts(seriesId: $0, from: snapshot) != false }
    return try read { db in
      var libraries: [String: String] = [:]
      for chunk in Self.chunkedSQLValues(Array(current), chunkSize: Self.recordFetchChunkSize) {
        var sql = "SELECT series_id, library_id FROM komga_series WHERE instance_id = ? AND is_unavailable = 0"
        var arguments: StatementArguments = [instanceId]
        Self.appendSQLInFilter(column: "series_id", values: chunk, sql: &sql, arguments: &arguments)
        for row in try Row.fetchAll(db, sql: sql, arguments: arguments) {
          libraries[row["series_id"]] = row["library_id"]
        }
      }
      return libraries
    }
  }

  /// Only pending or held progress can override the server's membership. An
  /// unrelated cached book may predate the most recent series summary.
  func applySeriesProgress(
    _ members: [String: [String: ReadStatus]], from snapshot: CatalogSnapshot
  ) throws -> Set<String> {
    try validate(snapshot)
    let instanceId = snapshot.instanceId
    let ids = members.keys.filter { progressRevisions[instanceId]?.accepts(seriesId: $0, from: snapshot) != false }
    guard !ids.isEmpty else { return [] }
    let changed = try write { db in
      let pending = try pendingSeriesProgress(db: db, instanceId: instanceId)
      var changed = Set<String>()
      for var series in try fetchSeriesByIds(db: db, ids: ids, instanceId: instanceId) {
        let id = series.seriesId
        guard let statuses = members[id] else { continue }
        let counts = SeriesReadingCounts(members: statuses, pending: pending[id] ?? [:])
        guard counts != SeriesReadingCounts(series) else { continue }
        counts.apply(to: &series)
        try save(series, db: db)
        changed.insert(id)
      }
      return changed
    }
    recordSeriesRead(ids, from: snapshot)
    return changed
  }
}
