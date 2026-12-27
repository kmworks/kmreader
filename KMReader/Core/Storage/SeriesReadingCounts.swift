import GRDB

/// A cached subset supplies lower bounds. Only a complete set can replace
/// the server's distribution for the whole series.
nonisolated struct SeriesReadingCounts {
  var read = 0
  var inProgress = 0
  var unread = 0

  var total: Int { read + inProgress + unread }

  init(read: Int = 0, inProgress: Int = 0, unread: Int = 0) {
    self.read = read
    self.inProgress = inProgress
    self.unread = unread
  }

  init(_ series: KomgaSeries) {
    self.init(read: series.booksReadCount, inProgress: series.booksInProgressCount, unread: series.booksUnreadCount)
  }

  mutating func add(status: Int, count: Int) {
    switch status {
    case 2: read += count
    case 1: inProgress += count
    default: unread += count
    }
  }

  func apply(to series: inout KomgaSeries, known: Self) {
    let total = series.booksCount
    // The cache may still include removed books while a catalog refresh is paging.
    let known = known.total <= total ? known : Self()
    let read = min(max(read, known.read), total - known.inProgress - known.unread)
    let inProgress = min(max(inProgress, known.inProgress), total - read - known.unread)
    series.booksReadCount = read
    series.booksInProgressCount = inProgress
    series.booksUnreadCount = total - read - inProgress
  }
}

extension DatabaseOperator {
  func cachedBookIds(db: Database, instanceId: String, seriesIds: Set<String>) throws -> [String: Set<String>] {
    var ids: [String: Set<String>] = [:]
    for chunk in Self.chunkedSQLValues(Array(seriesIds), chunkSize: Self.recordFetchChunkSize) {
      var sql = "SELECT series_id, book_id FROM komga_books WHERE instance_id = ? AND is_unavailable = 0"
      var arguments: StatementArguments = [instanceId]
      Self.appendSQLInFilter(column: "series_id", values: chunk, sql: &sql, arguments: &arguments)
      for row in try Row.fetchAll(db, sql: sql, arguments: arguments) {
        ids[row["series_id"], default: []].insert(row["book_id"])
      }
    }
    return ids
  }

  func cachedReadingCounts(db: Database, instanceId: String, seriesIds: Set<String>) throws -> [String:
    SeriesReadingCounts]
  {
    var counts: [String: SeriesReadingCounts] = [:]
    for chunk in Self.chunkedSQLValues(Array(seriesIds), chunkSize: Self.recordFetchChunkSize) {
      var sql = """
        SELECT series_id, COUNT(*) AS total,
          SUM(CASE WHEN progress_completed = 1 THEN 1 ELSE 0 END) AS finished,
          SUM(CASE WHEN COALESCE(progress_completed, 0) = 0 AND progress_page > 0 THEN 1 ELSE 0 END) AS started
        FROM komga_books WHERE instance_id = ? AND is_unavailable = 0
        """
      var arguments: StatementArguments = [instanceId]
      Self.appendSQLInFilter(column: "series_id", values: chunk, sql: &sql, arguments: &arguments)
      sql += " GROUP BY series_id"
      for row in try Row.fetchAll(db, sql: sql, arguments: arguments) {
        let read: Int = row["finished"]
        let started: Int = row["started"]
        let total: Int = row["total"]
        counts[row["series_id"]] = SeriesReadingCounts(read: read, inProgress: started, unread: total - read - started)
      }
    }
    return counts
  }
}
