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

  /// Repoints a local book at a renamed managed file while preserving its
  /// book id, reading progress, bookmarks, and derived artifacts.
  func updateLocalBookFilePath(
    instanceId: String,
    bookId: String,
    newRelativePath: String,
    fileMtime: Date?
  ) throws {
    try write { db in
      guard
        var file = try LocalBookFile.fetchOne(
          db, key: ["instance_id": instanceId, "book_id": bookId])
      else { return }
      file.relativePath = newRelativePath
      file.fileMtime = fileMtime
      try file.save(db)

      let localURL = "local://\(newRelativePath)"
      if var book = try KomgaBook.fetchOne(
        db, key: CompositeID.generate(instanceId: instanceId, id: bookId))
      {
        book.url = localURL
        try book.save(db)
      }
      if var series = try KomgaSeries.fetchOne(
        db, key: CompositeID.generate(instanceId: instanceId, id: bookId))
      {
        series.url = localURL
        try series.save(db)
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
        try series.save(db)
        try book.save(db)
        try file.save(db)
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
        }
      }

      _ = try refreshLocalLibraryMetrics(
        db: db, instanceId: instanceId, libraryId: file.libraryId)
      return file
    }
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
