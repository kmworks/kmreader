//
// DatabaseOperator+LocalSources.swift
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

  func fetchLocalSource(instanceId: String, libraryId: String) -> LocalSource? {
    try? read { db in
      try LocalSource.fetchOne(
        db, key: ["instance_id": instanceId, "library_id": libraryId])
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

  func updateLocalSourceBookmark(
    instanceId: String,
    libraryId: String,
    bookmarkData: Data
  ) throws {
    try write { db in
      try db.execute(
        sql: "UPDATE local_sources SET bookmark_data = ? WHERE instance_id = ? AND library_id = ?",
        arguments: [bookmarkData, instanceId, libraryId]
      )
    }
  }

  /// Updates a linked library's display name, scanner, and metadata options.
  /// Returns true when series grouping may have changed and a rescan is needed.
  func updateLocalFolderLibrary(
    instanceId: String,
    libraryId: String,
    name: String,
    oneshotsDirectory: String?,
    importComicInfoCollections: Bool,
    importComicInfoReadLists: Bool
  ) throws -> Bool {
    try write { db in
      guard
        var source = try LocalSource.fetchOne(
          db, key: ["instance_id": instanceId, "library_id": libraryId]),
        source.kind == .folder,
        var library =
          try KomgaLibrary
          .filter(Column("instance_id") == instanceId && Column("library_id") == libraryId)
          .fetchOne(db)
      else {
        throw AppErrorType.missingRequiredData(message: "Local library no longer exists.")
      }
      let groupingChanged = source.oneshotsDirectory != oneshotsDirectory
      library.name = name
      source.oneshotsDirectory = oneshotsDirectory
      source.importComicInfoCollections = importComicInfoCollections
      source.importComicInfoReadLists = importComicInfoReadLists
      try library.save(db)
      try source.save(db)
      return groupingChanged
    }
  }

  func updateLocalSourceLastScannedAt(
    instanceId: String,
    libraryId: String,
    date: Date
  ) throws {
    try write { db in
      try db.execute(
        sql: "UPDATE local_sources SET last_scanned_at = ? WHERE instance_id = ? AND library_id = ?",
        arguments: [date, instanceId, libraryId]
      )
    }
  }

  /// Deletes a linked folder library and all of its catalog rows. User files
  /// on disk are never touched; returns the removed file mappings so callers
  /// can clean up derived artifacts and caches.
  func deleteLocalLibrary(
    instanceId: String, libraryId: String
  ) throws -> (files: [LocalBookFile], listChanges: LocalListChanges) {
    try write { db in
      let files =
        try LocalBookFile
        .filter(Column("instance_id") == instanceId && Column("library_id") == libraryId)
        .fetchAll(db)
      let bookIds = files.map(\.bookId)
      let seriesIds =
        try KomgaSeries
        .filter(Column("instance_id") == instanceId && Column("library_id") == libraryId)
        .fetchAll(db)
        .map(\.seriesId)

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
      let listChanges = try pruneLocalListMemberships(
        db: db, instanceId: instanceId, bookIds: Set(bookIds), seriesIds: Set(seriesIds))

      try refreshAllLibrariesAggregate(db: db, instanceId: instanceId)
      return (files, listChanges)
    }
  }
}
