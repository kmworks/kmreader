//
// DatabaseOperator+LocalSeriesGrouping.swift
//
//

import Foundation
import GRDB

extension DatabaseOperator {
  func fetchLocalSeriesSources(instanceId: String, libraryId: String) throws -> [LocalSeriesSource] {
    try read { db in
      try LocalSeriesSource
        .filter(Column("instance_id") == instanceId && Column("library_id") == libraryId)
        .fetchAll(db)
    }
  }

  func fetchLocalSeriesSource(instanceId: String, seriesId: String) -> LocalSeriesSource? {
    try? read { db in
      try LocalSeriesSource.fetchOne(
        db, key: ["instance_id": instanceId, "series_id": seriesId])
    }
  }

  func fetchBookSeriesId(instanceId: String, bookId: String) -> String? {
    try? read { db in
      try KomgaBook.fetchOne(
        db, key: CompositeID.generate(instanceId: instanceId, id: bookId))?.seriesId
    }
  }

  /// Lightweight `(book_id, series_id)` projection for a whole library,
  /// avoiding full `KomgaBook` row decodes (pages/manifests) during scans.
  func fetchLocalBookSeriesIds(instanceId: String, libraryId: String) throws -> [String: String] {
    try read { db in
      let rows = try Row.fetchAll(
        db,
        sql: "SELECT book_id, series_id FROM komga_books WHERE instance_id = ? AND library_id = ?",
        arguments: [instanceId, libraryId]
      )
      return rows.reduce(into: [:]) { result, row in
        let bookId: String = row["book_id"]
        let seriesId: String = row["series_id"]
        result[bookId] = seriesId
      }
    }
  }

  func saveLocalSeriesSource(_ mapping: LocalSeriesSource) throws {
    try write { db in
      var mapping = mapping
      guard
        try KomgaLibrary
          .filter(Column("instance_id") == mapping.instanceId && Column("library_id") == mapping.libraryId)
          .fetchCount(db) > 0
      else {
        throw AppErrorType.missingRequiredData(message: "Local library no longer exists.")
      }
      try mapping.save(db)
    }
  }

  func updateLocalSeriesSourcePath(
    instanceId: String,
    seriesId: String,
    newRelativePath: String,
    newName: String
  ) throws {
    try write { db in
      guard
        var mapping = try LocalSeriesSource.fetchOne(
          db, key: ["instance_id": instanceId, "series_id": seriesId])
      else { return }
      mapping.relativePath = newRelativePath
      try mapping.save(db)

      let compositeId = CompositeID.generate(instanceId: instanceId, id: seriesId)
      if var series = try KomgaSeries.fetchOne(db, key: compositeId) {
        series.url = "local-folder://\(mapping.libraryId)/\(newRelativePath)"
        series.name = newName
        series.metaTitle = newName
        series.metaTitleSort = newName
        series.lastModified = Date()
        let existing = series.metadata
        series.updateMetadata(
          LocalCatalogWriter.makeSeriesMetadata(
            title: newName,
            summary: existing?.summary,
            readingDirection: existing?.readingDirection,
            publisher: existing?.publisher,
            language: existing?.language,
            genres: existing?.genres ?? [],
            tags: existing?.tags ?? [],
            totalBookCount: existing?.totalBookCount,
            created: existing?.created,
            status: existing?.status ?? SeriesStatus.ongoing.rawValue
          ),
          raw: nil
        )
        try series.save(db)
      }
      let books =
        try KomgaBook
        .filter(Column("instance_id") == instanceId && Column("series_id") == seriesId)
        .fetchAll(db)
      for var book in books {
        book.seriesTitle = newName
        try book.save(db)
      }
    }
  }

  /// Sets every book in a local series read or unread inside one transaction.
  func setLocalSeriesReadStatus(
    instanceId: String,
    seriesId: String,
    completed: Bool
  ) async throws {
    try write { db in
      let books = try fetchBooks(db: db, instanceId: instanceId, seriesId: seriesId)
      for var book in books {
        let oldStatus = readingStatus(
          progressCompleted: book.progressCompleted, progressPage: book.progressPage)
        let newStatus: Int
        if completed {
          guard oldStatus != 2 else { continue }
          let page = max(1, book.mediaPagesCount)
          book.updateReadProgress(
            ReadProgress(
              page: page, completed: true, readDate: Date(),
              created: book.readProgress?.created ?? Date(), lastModified: Date()))
          newStatus = 2
        } else {
          guard oldStatus != 0 || book.epubProgressionRaw != nil else { continue }
          book.updateReadProgress(nil)
          book.epubProgressionRaw = nil
          try PendingProgress
            .filter(Column("instance_id") == instanceId && Column("book_id") == book.bookId)
            .deleteAll(db)
          try db.execute(
            sql: "DELETE FROM epub_local_positions WHERE instance_id = ? AND book_id = ?",
            arguments: [instanceId, book.bookId]
          )
          newStatus = 0
        }
        try save(book, db: db)
        if oldStatus != newStatus {
          updateSeriesReadingCounts(
            db: db, seriesId: seriesId, instanceId: instanceId,
            oldStatus: oldStatus, newStatus: newStatus)
        }
      }
    }
  }

  /// Finds or creates a metadata-series mapping inside the current write
  /// transaction, so a failed book write never leaves an orphan mapping.
  /// Keys are `/series/<normalized title>` so they can never collide with a
  /// first-level folder name.
  func resolveMetadataSeriesId(
    db: Database,
    instanceId: String,
    libraryId: String,
    title: String
  ) throws -> String {
    let normalized = title.precomposedStringWithCanonicalMapping
      .trimmingCharacters(in: .whitespacesAndNewlines)
      .lowercased()
    let mappingKey = "/series/\(normalized)"
    if let existing =
      try LocalSeriesSource
      .filter(
        Column("instance_id") == instanceId
          && Column("library_id") == libraryId
          && Column("relative_path") == mappingKey
      )
      .fetchOne(db)
    {
      return existing.seriesId
    }
    let seriesId = UUID().uuidString
    var mapping = LocalSeriesSource(
      instanceId: instanceId,
      seriesId: seriesId,
      libraryId: libraryId,
      relativePath: mappingKey
    )
    try mapping.save(db)
    return seriesId
  }

  /// Regroups an existing standalone local EPUB into its metadata-derived
  /// series when an import from an earlier version was still a oneshot.
  func regroupBookIntoMetadataSeries(
    instanceId: String,
    bookId: String,
    metadata: ExtractedLocalBookMetadata
  ) throws -> Bool {
    try write { db in
      try regroupBookIntoMetadataSeries(
        db: db, instanceId: instanceId, bookId: bookId, metadata: metadata)
    }
  }

  @discardableResult
  func regroupBookIntoMetadataSeries(
    db: Database,
    instanceId: String,
    bookId: String,
    metadata: ExtractedLocalBookMetadata
  ) throws -> Bool {
    guard let rawTitle = metadata.seriesGroupingTitle,
      var book = try KomgaBook.fetchOne(
        db, key: CompositeID.generate(instanceId: instanceId, id: bookId)),
      book.seriesId == bookId
    else { return false }
    let seriesId = try resolveMetadataSeriesId(
      db: db,
      instanceId: instanceId,
      libraryId: book.libraryId,
      title: rawTitle
    )
    guard seriesId != bookId else { return false }
    let title = rawTitle.precomposedStringWithCanonicalMapping
      .trimmingCharacters(in: .whitespacesAndNewlines)
    book.seriesId = seriesId
    book.oneshot = false
    book.seriesTitle = title

    let existingMetadata = book.metadata
    let numberSort = metadata.numberSort ?? existingMetadata?.numberSort ?? 1
    book.number = numberSort
    let numberString =
      metadata.number
      ?? (Int(exactly: numberSort).map(String.init) ?? String(numberSort))
    let mergedSummary = metadata.summary ?? existingMetadata?.summary
    let updatedMetadata =
      existingMetadata?
      .updating(
        lastModified: Date().ISO8601Format(),
        summary: mergedSummary,
        number: numberString,
        numberSort: numberSort,
        authors: metadata.authors.isEmpty ? existingMetadata?.authors : metadata.authors,
        tags: metadata.tags.isEmpty ? existingMetadata?.tags : metadata.tags
      )
      ?? BookMetadata(
        created: Date().ISO8601Format(),
        lastModified: Date().ISO8601Format(),
        title: book.name,
        titleLock: nil,
        summary: metadata.summary,
        summaryLock: nil,
        number: numberString,
        numberLock: nil,
        numberSort: numberSort,
        numberSortLock: nil,
        releaseDate: nil,
        releaseDateLock: nil,
        authors: metadata.authors.isEmpty ? nil : metadata.authors,
        authorsLock: nil,
        notableEntities: nil,
        notableEntitiesLock: nil,
        tags: metadata.tags.isEmpty ? nil : metadata.tags,
        tagsLock: nil,
        isbn: nil,
        isbnLock: nil,
        links: nil,
        linksLock: nil
      )
    book.updateMetadata(updatedMetadata, raw: nil)
    try book.update(db)

    let seriesKey = CompositeID.generate(instanceId: instanceId, id: seriesId)
    if var series = try KomgaSeries.fetchOne(db, key: seriesKey) {
      series.lastModified = Date()
      try series.save(db)
    } else {
      let now = Date()
      var series = KomgaSeries(
        seriesId: seriesId,
        libraryId: book.libraryId,
        instanceId: instanceId,
        name: title,
        url: "local-folder://\(book.libraryId)/series:\(title)",
        created: now,
        lastModified: now,
        booksCount: 0,
        booksReadCount: 0,
        booksUnreadCount: 0,
        booksInProgressCount: 0,
        metadata: .empty,
        booksMetadata: .empty,
        isUnavailable: false,
        oneshot: false
      )
      series.metaTitle = title
      series.metaTitleSort = title
      series.updateMetadata(
        LocalCatalogWriter.makeSeriesMetadata(
          title: title,
          summary: nil,
          readingDirection: metadata.readingDirection,
          publisher: metadata.publisher,
          language: metadata.language,
          genres: metadata.genres,
          tags: metadata.tags,
          totalBookCount: nil
        ),
        raw: nil
      )
      try series.save(db)
    }

    // Remove the now-empty oneshot series shell.
    try KomgaSeries.deleteOne(
      db, key: CompositeID.generate(instanceId: instanceId, id: bookId))
    try refreshLocalSeriesMetrics(db: db, instanceId: instanceId, seriesId: seriesId)
    _ = try refreshLocalLibraryMetrics(
      db: db, instanceId: instanceId, libraryId: book.libraryId)
    return true
  }

  /// Removes metadata-series mappings that no longer have any member books.
  func deleteEmptyMetadataSeriesMappings(instanceId: String) throws {
    try write { db in
      let mappings =
        try LocalSeriesSource
        .filter(
          Column("instance_id") == instanceId
            && Column("relative_path").like("/series/%")
        )
        .fetchAll(db)
      for mapping in mappings {
        let inUse =
          try KomgaBook
          .filter(Column("instance_id") == instanceId && Column("series_id") == mapping.seriesId)
          .fetchCount(db) > 0
        if !inUse {
          try KomgaSeries.deleteOne(
            db, key: CompositeID.generate(instanceId: instanceId, id: mapping.seriesId))
          try mapping.delete(db)
        }
      }
    }
  }
}
