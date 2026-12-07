//
// DatabaseOperator+LocalMetrics.swift
//
//

import Foundation
import GRDB

extension DatabaseOperator {
  /// Recomputes a local series' book/read/unread/in-progress counts from its
  /// member books inside the current transaction.
  func refreshLocalSeriesMetrics(db: Database, instanceId: String, seriesId: String) throws {
    guard
      var series = try KomgaSeries.fetchOne(
        db, key: CompositeID.generate(instanceId: instanceId, id: seriesId))
    else { return }

    let row = try Row.fetchOne(
      db,
      sql: """
        SELECT
          COUNT(*) AS total,
          COALESCE(SUM(CASE WHEN progress_completed = 1 THEN 1 ELSE 0 END), 0) AS read,
          COALESCE(SUM(CASE WHEN progress_completed = 0 AND progress_read_date IS NOT NULL THEN 1 ELSE 0 END), 0) AS in_progress
        FROM komga_books
        WHERE instance_id = ? AND series_id = ?
        """,
      arguments: [instanceId, seriesId]
    )
    let total: Int = row?["total"] ?? 0
    let read: Int = row?["read"] ?? 0
    let inProgress: Int = row?["in_progress"] ?? 0
    series.booksCount = total
    series.booksReadCount = read
    series.booksInProgressCount = inProgress
    series.booksUnreadCount = max(0, total - read - inProgress)
    series.lastModified = Date()
    try series.save(db)
    try refreshLocalSeriesReadingDirection(db: db, instanceId: instanceId, seriesId: seriesId)
  }

  /// Applies Komga's `SeriesMetadataLifecycle` rule for local EPUB series:
  /// the most frequent non-null `page-progression-direction` across member
  /// EPUBs wins (ties broken by book order). A locked direction is preserved,
  /// and an existing direction is kept when no EPUB declares one.
  func refreshLocalSeriesReadingDirection(db: Database, instanceId: String, seriesId: String) throws {
    guard
      var series = try KomgaSeries.fetchOne(
        db, key: CompositeID.generate(instanceId: instanceId, id: seriesId))
    else { return }
    let existing = series.metadata ?? .empty
    guard existing.readingDirectionLock != true else { return }

    let rows = try Row.fetchAll(
      db,
      sql: """
        SELECT json_extract(web_pub_manifest_raw, '$.metadata.readingProgression') AS progression
        FROM komga_books
        WHERE instance_id = ? AND series_id = ? AND media_profile = ?
        ORDER BY meta_number_sort ASC, book_id ASC
        """,
      arguments: [instanceId, seriesId, MediaProfile.epub.rawValue]
    )

    var counts: [String: Int] = [:]
    var orderedDirections: [String] = []
    for row in rows {
      let progression: String? = row["progression"]
      let direction: String?
      switch progression?.lowercased() {
      case "rtl": direction = ReadingDirection.rtl.rawValue
      case "ltr": direction = ReadingDirection.ltr.rawValue
      default: direction = nil
      }
      guard let direction else { continue }
      if counts[direction] == nil {
        orderedDirections.append(direction)
      }
      counts[direction, default: 0] += 1
    }

    let resolved = orderedDirections.max { counts[$0, default: 0] < counts[$1, default: 0] }
    guard let resolved, existing.readingDirection != resolved else { return }

    series.updateMetadata(
      LocalCatalogWriter.makeSeriesMetadata(
        title: existing.title.isEmpty ? series.name : existing.title,
        summary: existing.summary,
        readingDirection: resolved,
        publisher: existing.publisher,
        language: existing.language,
        genres: existing.genres ?? [],
        tags: existing.tags ?? [],
        totalBookCount: existing.totalBookCount,
        created: existing.created,
        status: existing.status ?? SeriesStatus.ongoing.rawValue
      ),
      raw: nil
    )
    series.lastModified = Date()
    try series.save(db)
  }

  @discardableResult
  func refreshLocalLibraryMetrics(
    db: Database,
    instanceId: String,
    libraryId: String
  ) throws -> KomgaLibrary? {
    guard
      var library =
        try KomgaLibrary
        .filter(Column("instance_id") == instanceId && Column("library_id") == libraryId)
        .fetchOne(db)
    else { return nil }

    let libraryRow = try Row.fetchOne(
      db,
      sql: """
        SELECT COUNT(*) AS books_count, COALESCE(SUM(size_bytes), 0) AS total_size
        FROM komga_books
        WHERE instance_id = ? AND library_id = ?
        """,
      arguments: [instanceId, libraryId]
    )
    let libraryBooks: Int = libraryRow?["books_count"] ?? 0
    let librarySize: Double = libraryRow?["total_size"] ?? 0
    let seriesCount =
      try KomgaSeries
      .filter(Column("instance_id") == instanceId && Column("library_id") == libraryId)
      .fetchCount(db)

    library.booksCount = Double(libraryBooks)
    library.seriesCount = Double(seriesCount)
    library.fileSize = librarySize
    try library.save(db)
    try refreshAllLibrariesAggregate(db: db, instanceId: instanceId)
    return library
  }

  func refreshAllLibrariesAggregate(db: Database, instanceId: String) throws {
    let aggregateRow = try Row.fetchOne(
      db,
      sql: """
        SELECT COUNT(*) AS books_count, COALESCE(SUM(size_bytes), 0) AS total_size
        FROM komga_books
        WHERE instance_id = ?
        """,
      arguments: [instanceId]
    )
    let allBooks: Int = aggregateRow?["books_count"] ?? 0
    let allSize: Double = aggregateRow?["total_size"] ?? 0
    let allSeriesCount =
      try KomgaSeries
      .filter(Column("instance_id") == instanceId)
      .fetchCount(db)

    let allLibrariesId = KomgaLibrary.allLibrariesId
    var aggregate =
      try fetchLibraryRecords(db: db, instanceId: instanceId)
      .first { $0.libraryId == allLibrariesId }
      ?? KomgaLibrary(
        instanceId: instanceId,
        libraryId: allLibrariesId,
        name: "All Libraries"
      )
    aggregate.booksCount = Double(allBooks)
    aggregate.seriesCount = Double(allSeriesCount)
    aggregate.fileSize = allSize
    aggregate.sidecarsCount = 0
    try save(aggregate, db: db)
  }
}
