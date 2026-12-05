//
// DatabaseOperator+LocalLibrary.swift
//
//

import Foundation
import GRDB

extension DatabaseOperator {
  func fetchLocalSource(instanceId: String, libraryId: String) -> LocalSource? {
    try? read { db in
      try LocalSource.fetchOne(db, key: ["instance_id": instanceId, "library_id": libraryId])
    }
  }

  func fetchLocalSources(instanceId: String) -> [LocalSource] {
    (try? read { db in
      try LocalSource
        .filter(Column("instance_id") == instanceId)
        .fetchAll(db)
    }) ?? []
  }

  func upsertLocalSource(_ source: LocalSource) throws {
    try write { db in
      var source = source
      try source.save(db)
    }
  }

  func saveLocalLibrary(_ library: KomgaLibrary) throws {
    try write { db in
      var library = library
      try library.save(db)
    }
  }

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

  func fetchLocalBookFileByHash(instanceId: String, partialHash: String) -> LocalBookFile? {
    guard !partialHash.isEmpty else { return nil }
    return try? read { db in
      try LocalBookFile
        .filter(Column("instance_id") == instanceId && Column("partial_hash") == partialHash)
        .fetchOne(db)
    }
  }

  func saveLocalBook(
    book: KomgaBook,
    series: KomgaSeries,
    file: LocalBookFile
  ) throws {
    try write { db in
      var series = series
      var book = book
      var file = file
      try series.save(db)
      try book.save(db)
      try file.save(db)
      _ = try refreshLocalLibraryMetrics(
        db: db, instanceId: file.instanceId, libraryId: file.libraryId)
    }
  }

  /// Deletes a local book's database rows and refreshes library metrics.
  /// Returns the file mapping so the caller can remove managed files on disk.
  func deleteLocalBook(instanceId: String, bookId: String) throws -> LocalBookFile? {
    try write { db in
      guard
        let file = try LocalBookFile.fetchOne(
          db, key: ["instance_id": instanceId, "book_id": bookId])
      else { return nil }

      let compositeId = CompositeID.generate(instanceId: instanceId, id: bookId)
      let book = try KomgaBook.fetchOne(db, key: compositeId)
      try LocalBookFile.deleteOne(db, key: ["instance_id": instanceId, "book_id": bookId])
      try KomgaBook.deleteOne(db, key: compositeId)
      try EpubBookmark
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

    let books =
      try KomgaBook
      .filter(Column("instance_id") == instanceId && Column("library_id") == libraryId)
      .fetchAll(db)
    let seriesCount =
      try KomgaSeries
      .filter(Column("instance_id") == instanceId && Column("library_id") == libraryId)
      .fetchCount(db)

    let totalSize = Double(books.reduce(Int64(0)) { $0 + $1.sizeBytes })
    library.booksCount = Double(books.count)
    library.seriesCount = Double(seriesCount)
    library.fileSize = totalSize
    try library.save(db)

    let allLibrariesId = KomgaLibrary.allLibrariesId
    var aggregate =
      try fetchLibraryRecords(db: db, instanceId: instanceId)
      .first { $0.libraryId == allLibrariesId }
      ?? KomgaLibrary(
        instanceId: instanceId,
        libraryId: allLibrariesId,
        name: "All Libraries"
      )
    aggregate.booksCount = Double(books.count)
    aggregate.seriesCount = Double(seriesCount)
    aggregate.fileSize = totalSize
    aggregate.sidecarsCount = 0
    try save(aggregate, db: db)
    return library
  }
}
