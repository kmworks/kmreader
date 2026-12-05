//
// DatabaseOperator+LocalLibrary.swift
//
//

import Foundation
import GRDB

extension DatabaseOperator {
  func fetchLocalLibraryRecord(instanceId: String, libraryId: String) -> KomgaLibrary? {
    try? read { db in
      try KomgaLibrary
        .filter(Column("instance_id") == instanceId && Column("library_id") == libraryId)
        .fetchOne(db)
    }
  }

  func fetchLocalSources(instanceId: String) throws -> [LocalSource] {
    try read { db in
      try LocalSource
        .filter(Column("instance_id") == instanceId)
        .fetchAll(db)
    }
  }

  func fetchLocalSeriesSources(instanceId: String, libraryId: String) throws -> [LocalSeriesSource] {
    try read { db in
      try LocalSeriesSource
        .filter(Column("instance_id") == instanceId && Column("library_id") == libraryId)
        .fetchAll(db)
    }
  }

  func saveLocalSeriesSource(_ mapping: LocalSeriesSource) throws {
    try write { db in
      var mapping = mapping
      try mapping.save(db)
    }
  }

  func saveLocalFolderLibrary(library: KomgaLibrary, source: LocalSource) throws {
    try write { db in
      var library = library
      var source = source
      try library.save(db)
      try source.save(db)
      _ = try refreshLocalLibraryMetrics(
        db: db, instanceId: source.instanceId, libraryId: source.libraryId)
    }
  }

  func updateLocalSource(_ source: LocalSource) throws {
    try write { db in
      var source = source
      try source.save(db)
    }
  }

  func updateLocalSeriesSourcePath(
    instanceId: String,
    seriesId: String,
    newRelativePath: String
  ) throws {
    try write { db in
      guard
        var mapping = try LocalSeriesSource.fetchOne(
          db, key: ["instance_id": instanceId, "series_id": seriesId])
      else { return }
      mapping.relativePath = newRelativePath
      try mapping.save(db)

      if var series = try KomgaSeries.fetchOne(
        db, key: CompositeID.generate(instanceId: instanceId, id: seriesId))
      {
        series.url = "local-folder://\(newRelativePath)"
        series.lastModified = Date()
        try series.save(db)
      }
    }
  }

  /// Deletes a linked folder library and all of its catalog rows. User files
  /// on disk are never touched; returns the removed file mappings so callers
  /// can clean up derived artifacts and caches.
  func deleteLocalLibrary(instanceId: String, libraryId: String) throws -> [LocalBookFile] {
    try write { db in
      let files =
        try LocalBookFile
        .filter(Column("instance_id") == instanceId && Column("library_id") == libraryId)
        .fetchAll(db)
      let bookIds = files.map(\.bookId)

      for bookId in bookIds {
        try EpubBookmark
          .filter(Column("instance_id") == instanceId && Column("book_id") == bookId)
          .deleteAll(db)
        try MangaTranslationRecord
          .filter(Column("instance_id") == instanceId && Column("book_id") == bookId)
          .deleteAll(db)
        try PendingProgress
          .filter(Column("instance_id") == instanceId && Column("book_id") == bookId)
          .deleteAll(db)
        try db.execute(
          sql: "DELETE FROM epub_local_positions WHERE instance_id = ? AND book_id = ?",
          arguments: [instanceId, bookId]
        )
      }

      try LocalBookFile
        .filter(Column("instance_id") == instanceId && Column("library_id") == libraryId)
        .deleteAll(db)
      try LocalSeriesSource
        .filter(Column("instance_id") == instanceId && Column("library_id") == libraryId)
        .deleteAll(db)
      try KomgaBook
        .filter(Column("instance_id") == instanceId && Column("library_id") == libraryId)
        .deleteAll(db)
      try KomgaSeries
        .filter(Column("instance_id") == instanceId && Column("library_id") == libraryId)
        .deleteAll(db)
      try LocalSource
        .filter(Column("instance_id") == instanceId && Column("library_id") == libraryId)
        .deleteAll(db)
      try KomgaLibrary
        .filter(Column("instance_id") == instanceId && Column("library_id") == libraryId)
        .deleteAll(db)

      _ = try refreshLocalLibraryMetrics(
        db: db, instanceId: instanceId, libraryId: LocalInstance.defaultLibraryId)
      return files
    }
  }

  func fetchLocalBookFile(instanceId: String, bookId: String) -> LocalBookFile? {
    try? read { db in
      try LocalBookFile.fetchOne(db, key: ["instance_id": instanceId, "book_id": bookId])
    }
  }

  func fetchLocalBookFiles(instanceId: String, libraryId: String) throws -> [LocalBookFile] {
    try read { db in
      try LocalBookFile
        .filter(Column("instance_id") == instanceId && Column("library_id") == libraryId)
        .fetchAll(db)
    }
  }

  func fetchLocalBookFileByPartialHash(
    instanceId: String,
    partialHash: String,
    fileSize: Int64
  ) -> LocalBookFile? {
    guard !partialHash.isEmpty else { return nil }
    return try? read { db in
      try LocalBookFile
        .filter(
          Column("instance_id") == instanceId
            && Column("partial_hash") == partialHash
            && Column("file_size") == fileSize
        )
        .fetchOne(db)
    }
  }

  func fetchLocalBookFileByFullHash(instanceId: String, fullHash: String) -> LocalBookFile? {
    guard !fullHash.isEmpty else { return nil }
    return try? read { db in
      try LocalBookFile
        .filter(Column("instance_id") == instanceId && Column("full_hash") == fullHash)
        .fetchOne(db)
    }
  }

  /// Repoints a local book at a renamed or moved file while preserving its
  /// book id, reading progress, bookmarks, and derived artifacts.
  func updateLocalBookLocation(
    instanceId: String,
    bookId: String,
    newRelativePath: String,
    newSeriesId: String? = nil,
    fileMtime: Date?
  ) throws {
    try write { db in
      guard
        var file = try LocalBookFile.fetchOne(
          db, key: ["instance_id": instanceId, "book_id": bookId])
      else { return }
      let existingBook = try KomgaBook.fetchOne(
        db, key: CompositeID.generate(instanceId: instanceId, id: bookId))
      let oldSeriesId = existingBook?.seriesId
      let targetSeriesId = newSeriesId ?? existingBook?.seriesId

      file.relativePath = newRelativePath
      file.fileMtime = fileMtime
      try file.save(db)

      let localURL = "local://\(newRelativePath)"
      if var book = existingBook {
        book.url = localURL
        if let targetSeriesId, targetSeriesId != oldSeriesId {
          if try KomgaSeries.fetchOne(
            db, key: CompositeID.generate(instanceId: instanceId, id: targetSeriesId)) == nil
          {
            let now = Date()
            let isOneshot = targetSeriesId == bookId
            let title = isOneshot ? (book.metadata?.title ?? book.name) : targetSeriesId
            var shell = KomgaSeries(
              seriesId: targetSeriesId,
              libraryId: book.libraryId,
              instanceId: instanceId,
              name: title,
              url: isOneshot ? localURL : "local-folder://\(book.libraryId)/\(title)",
              created: now,
              lastModified: now,
              booksCount: 0,
              booksReadCount: 0,
              booksUnreadCount: 0,
              booksInProgressCount: 0,
              metadata: .empty,
              booksMetadata: .empty,
              isUnavailable: false,
              oneshot: isOneshot
            )
            shell.metaTitle = title
            shell.metaTitleSort = title
            try shell.save(db)
          }
          book.seriesId = targetSeriesId
        }
        try book.save(db)
      }
      if var series = try KomgaSeries.fetchOne(
        db, key: CompositeID.generate(instanceId: instanceId, id: bookId)),
        series.oneshot
      {
        series.url = localURL
        try series.save(db)
      }

      if let oldSeriesId {
        if try KomgaBook
          .filter(Column("instance_id") == instanceId && Column("series_id") == oldSeriesId)
          .fetchCount(db) == 0
        {
          try KomgaSeries.deleteOne(
            db, key: CompositeID.generate(instanceId: instanceId, id: oldSeriesId))
          try LocalSeriesSource
            .filter(Column("instance_id") == instanceId && Column("series_id") == oldSeriesId)
            .deleteAll(db)
        } else {
          refreshLocalSeriesMetrics(db: db, instanceId: instanceId, seriesId: oldSeriesId)
        }
      }
      if let targetSeriesId, targetSeriesId != oldSeriesId {
        refreshLocalSeriesMetrics(db: db, instanceId: instanceId, seriesId: targetSeriesId)
      }
    }
  }

  /// Saves a local book and its catalog rows. When `stagingURL` and
  /// `destination` are provided, the staged file is moved into place inside
  /// the same write transaction so a committed mapping never points at a
  /// missing file (and a failed write rolls the move back).
  func saveLocalBook(
    book: KomgaBook,
    series: KomgaSeries,
    file: LocalBookFile,
    seriesSource: LocalSeriesSource? = nil,
    stagingURL: URL? = nil,
    destination: URL? = nil
  ) throws {
    try write { db in
      if let stagingURL, let destination {
        guard !FileManager.default.fileExists(atPath: destination.path) else {
          throw AppErrorType.operationFailed(
            message: "Destination already exists: \(destination.lastPathComponent)")
        }
        try FileManager.default.moveItem(at: stagingURL, to: destination)
      }
      do {
        var series = series
        var book = book
        var file = file
        if var seriesSource = seriesSource {
          try seriesSource.save(db)
        }

        let seriesKey = CompositeID.generate(instanceId: series.instanceId, id: series.seriesId)
        if var existing = try KomgaSeries.fetchOne(db, key: seriesKey) {
          // Preserve the existing series' identity and metadata on rescans.
          existing.lastModified = Date()
          try existing.save(db)
        } else {
          try series.save(db)
        }
        try book.save(db)
        try file.save(db)
        refreshLocalSeriesMetrics(db: db, instanceId: file.instanceId, seriesId: book.seriesId)
        _ = try refreshLocalLibraryMetrics(
          db: db, instanceId: file.instanceId, libraryId: file.libraryId)
      } catch {
        if let stagingURL, let destination {
          try? FileManager.default.moveItem(at: destination, to: stagingURL)
        }
        throw error
      }
      // If the SQLite COMMIT itself fails after this closure returns, the
      // moved file is adopted by the next reconcile rather than lost.
    }
  }

  /// Deletes a local book's database rows and refreshes library metrics.
  /// When `expectedRelativePath` is given, refuses to delete a row that has
  /// been re-linked to a different file since the caller's snapshot.
  /// Returns the file mapping so the caller can remove managed files on disk.
  func deleteLocalBook(
    instanceId: String,
    bookId: String,
    expectedRelativePath: String? = nil
  ) throws -> LocalBookFile? {
    try write { db in
      guard
        let file = try LocalBookFile.fetchOne(
          db, key: ["instance_id": instanceId, "book_id": bookId]),
        expectedRelativePath == nil || file.relativePath == expectedRelativePath
      else { return nil }

      let compositeId = CompositeID.generate(instanceId: instanceId, id: bookId)
      let book = try KomgaBook.fetchOne(db, key: compositeId)
      try LocalBookFile.deleteOne(db, key: ["instance_id": instanceId, "book_id": bookId])
      try KomgaBook.deleteOne(db, key: compositeId)
      try EpubBookmark
        .filter(Column("instance_id") == instanceId && Column("book_id") == bookId)
        .deleteAll(db)
      try MangaTranslationRecord
        .filter(Column("instance_id") == instanceId && Column("book_id") == bookId)
        .deleteAll(db)
      try PendingProgress
        .filter(Column("instance_id") == instanceId && Column("book_id") == bookId)
        .deleteAll(db)
      try db.execute(
        sql: "DELETE FROM epub_local_positions WHERE instance_id = ? AND book_id = ?",
        arguments: [instanceId, bookId]
      )

      if let book {
        let remaining =
          try KomgaBook
          .filter(Column("instance_id") == instanceId && Column("series_id") == book.seriesId)
          .fetchCount(db)
        if remaining == 0 {
          let seriesCompositeId = CompositeID.generate(
            instanceId: instanceId, id: book.seriesId)
          try KomgaSeries.deleteOne(db, key: seriesCompositeId)
          try LocalSeriesSource
            .filter(Column("instance_id") == instanceId && Column("series_id") == book.seriesId)
            .deleteAll(db)
        } else {
          refreshLocalSeriesMetrics(db: db, instanceId: instanceId, seriesId: book.seriesId)
        }
      }

      _ = try refreshLocalLibraryMetrics(
        db: db, instanceId: instanceId, libraryId: file.libraryId)
      return file
    }
  }

  /// Recomputes a local series' book/read/unread/in-progress counts from its
  /// member books inside the current transaction.
  func refreshLocalSeriesMetrics(db: Database, instanceId: String, seriesId: String) {
    guard
      var series = try? KomgaSeries.fetchOne(
        db, key: CompositeID.generate(instanceId: instanceId, id: seriesId))
    else { return }

    let row = try? Row.fetchOne(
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
    try? series.save(db)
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
    return library
  }
}
