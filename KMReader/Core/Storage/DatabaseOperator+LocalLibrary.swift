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

  /// Finds or creates a metadata-series mapping inside the current write
  /// transaction, so a failed book write never leaves an orphan mapping.
  /// Keys are `/series/<normalized title>` so they can never collide with a
  /// first-level folder name.
  private func resolveMetadataSeriesId(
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

  func fetchLocalSeriesSource(instanceId: String, seriesId: String) -> LocalSeriesSource? {
    try? read { db in
      try LocalSeriesSource.fetchOne(
        db, key: ["instance_id": instanceId, "series_id": seriesId])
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

  func fetchBookSeriesId(instanceId: String, bookId: String) -> String? {
    try? read { db in
      try KomgaBook.fetchOne(
        db, key: CompositeID.generate(instanceId: instanceId, id: bookId))?.seriesId
    }
  }

  /// Regroups an existing standalone local EPUB into its metadata-derived
  /// series when an import from an earlier version was still a oneshot.
  func regroupBookIntoMetadataSeries(
    instanceId: String,
    bookId: String,
    metadata: ExtractedLocalBookMetadata
  ) throws -> Bool {
    try write { db in
      try regroupBookIntoMetadataSeries(db: db, instanceId: instanceId, bookId: bookId, metadata: metadata)
    }
  }

  @discardableResult
  private func regroupBookIntoMetadataSeries(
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
    book.updateMetadata(
      BookMetadata(
        created: existingMetadata?.created ?? Date().ISO8601Format(),
        lastModified: Date().ISO8601Format(),
        title: existingMetadata?.title ?? book.name,
        titleLock: existingMetadata?.titleLock,
        summary: metadata.summary ?? existingMetadata?.summary,
        summaryLock: existingMetadata?.summaryLock,
        number: numberString,
        numberLock: existingMetadata?.numberLock,
        numberSort: numberSort,
        numberSortLock: existingMetadata?.numberSortLock,
        releaseDate: existingMetadata?.releaseDate,
        releaseDateLock: existingMetadata?.releaseDateLock,
        authors: metadata.authors.isEmpty ? existingMetadata?.authors : metadata.authors,
        authorsLock: existingMetadata?.authorsLock,
        notableEntities: existingMetadata?.notableEntities,
        notableEntitiesLock: existingMetadata?.notableEntitiesLock,
        tags: metadata.tags.isEmpty ? existingMetadata?.tags : metadata.tags,
        tagsLock: existingMetadata?.tagsLock,
        isbn: existingMetadata?.isbn,
        isbnLock: existingMetadata?.isbnLock,
        links: existingMetadata?.links,
        linksLock: existingMetadata?.linksLock
      ),
      raw: nil
    )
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

      try refreshAllLibrariesAggregate(db: db, instanceId: instanceId)
      return files
    }
  }

  func fetchLocalBookFile(instanceId: String, bookId: String) -> LocalBookFile? {
    try? read { db in
      try LocalBookFile.fetchOne(db, key: ["instance_id": instanceId, "book_id": bookId])
    }
  }

  func fetchLocalBookFilePaths(instanceId: String, libraryId: String) async throws -> Set<String> {
    try read { db in
      let paths = try String.fetchAll(
        db,
        sql: "SELECT relative_path FROM local_book_files WHERE instance_id = ? AND library_id = ?",
        arguments: [instanceId, libraryId]
      )
      return Set(paths)
    }
  }

  func fetchLocalSource(instanceId: String, libraryId: String) -> LocalSource? {
    try? read { db in
      try LocalSource.fetchOne(
        db, key: ["instance_id": instanceId, "library_id": libraryId])
    }
  }

  func fetchLocalBookFiles(instanceId: String, libraryId: String) throws -> [LocalBookFile] {
    try read { db in
      try LocalBookFile
        .filter(Column("instance_id") == instanceId && Column("library_id") == libraryId)
        .fetchAll(db)
    }
  }

  func updateLocalBookFileMtimes(
    _ updates: [(bookId: String, fileSize: Int64, fileMtime: Date?, fileInode: Int64?)]
  ) async {
    guard !updates.isEmpty else { return }
    try? write { db in
      for update in updates {
        guard
          var file = try LocalBookFile.fetchOne(
            db, key: ["instance_id": LocalInstance.instanceId, "book_id": update.bookId])
        else { continue }
        file.fileSize = update.fileSize
        file.fileMtime = update.fileMtime
        if let fileInode = update.fileInode {
          file.fileInode = fileInode
        }
        try file.save(db)
      }
    }
  }

  func fetchLocalBookFileByPartialHash(
    instanceId: String,
    libraryId: String? = nil,
    partialHash: String,
    fileSize: Int64
  ) -> LocalBookFile? {
    guard !partialHash.isEmpty else { return nil }
    return try? read { db in
      var query =
        LocalBookFile
        .filter(
          Column("instance_id") == instanceId
            && Column("partial_hash") == partialHash
            && Column("file_size") == fileSize
        )
      if let libraryId {
        query = query.filter(Column("library_id") == libraryId)
      }
      return try query.fetchOne(db)
    }
  }

  func fetchLocalBookFileByFullHash(
    instanceId: String,
    libraryId: String? = nil,
    fullHash: String
  ) -> LocalBookFile? {
    guard !fullHash.isEmpty else { return nil }
    return try? read { db in
      var query =
        LocalBookFile
        .filter(Column("instance_id") == instanceId && Column("full_hash") == fullHash)
      if let libraryId {
        query = query.filter(Column("library_id") == libraryId)
      }
      return try query.fetchOne(db)
    }
  }

  /// Updates only file-derived fields on an existing local book when its
  /// linked original was modified or replaced in place, preserving reading
  /// progress, creation date, and download state.
  func refreshLocalBookContent(
    instanceId: String,
    bookId: String,
    fileSize: Int64,
    fileMtime: Date?,
    partialHash: String,
    fullHash: String,
    fileInode: Int64? = nil,
    metadata: ExtractedLocalBookMetadata
  ) throws {
    try write { db in
      let key = CompositeID.generate(instanceId: instanceId, id: bookId)
      guard var book = try KomgaBook.fetchOne(db, key: key) else { return }
      let now = Date()
      let formattedSize = ByteCountFormatter.string(fromByteCount: fileSize, countStyle: .file)
      let pagesCount =
        metadata.pages.isEmpty
        ? (metadata.webPubManifest?.readingOrder.count ?? 0)
        : metadata.pages.count

      book.sizeBytes = fileSize
      book.size = formattedSize
      book.lastModified = now
      book.updateMedia(
        Media(
          status: .ready,
          mediaType: metadata.mediaType,
          pagesCount: pagesCount,
          mediaProfile: metadata.mediaProfile
        ),
        raw: nil
      )
      if let bookMetadata = book.metadata {
        let refreshed = BookMetadata(
          created: bookMetadata.created,
          lastModified: now.ISO8601Format(),
          title: metadata.title,
          titleLock: bookMetadata.titleLock,
          summary: metadata.summary,
          summaryLock: bookMetadata.summaryLock,
          number: bookMetadata.number,
          numberLock: bookMetadata.numberLock,
          numberSort: bookMetadata.numberSort,
          numberSortLock: bookMetadata.numberSortLock,
          releaseDate: bookMetadata.releaseDate,
          releaseDateLock: bookMetadata.releaseDateLock,
          authors: metadata.authors.isEmpty ? nil : metadata.authors,
          authorsLock: bookMetadata.authorsLock,
          notableEntities: bookMetadata.notableEntities,
          notableEntitiesLock: bookMetadata.notableEntitiesLock,
          tags: metadata.tags.isEmpty ? nil : metadata.tags,
          tagsLock: bookMetadata.tagsLock,
          isbn: bookMetadata.isbn,
          isbnLock: bookMetadata.isbnLock,
          links: bookMetadata.links,
          linksLock: bookMetadata.linksLock
        )
        book.updateMetadata(refreshed, raw: nil)
      }
      book.pages = metadata.pages
      book.tableOfContents = metadata.tableOfContents.isEmpty ? nil : metadata.tableOfContents
      let oldManifestRaw = book.webPubManifestRaw
      book.webPubManifestRaw = metadata.webPubManifest.flatMap { RawCodableStore.encode($0) }
      if pagesCount > 0, let progress = book.readProgress, progress.page > pagesCount {
        book.updateReadProgress(
          ReadProgress(
            page: pagesCount,
            completed: progress.completed,
            readDate: progress.readDate,
            created: progress.created,
            lastModified: progress.lastModified
          ))
      }
      try save(book, db: db)
      if metadata.webPubManifest != nil, oldManifestRaw != book.webPubManifestRaw {
        try db.execute(
          sql: "DELETE FROM epub_local_positions WHERE instance_id = ? AND book_id = ?",
          arguments: [instanceId, bookId]
        )
        book.epubProgressionRaw = nil
        try save(book, db: db)
      }

      if book.oneshot,
        var series = try KomgaSeries.fetchOne(
          db, key: CompositeID.generate(instanceId: instanceId, id: book.seriesId))
      {
        let renamed = LocalCatalogWriter.makeSeriesMetadata(
          title: series.name,
          summary: metadata.summary,
          readingDirection: metadata.readingDirection,
          publisher: metadata.publisher,
          language: metadata.language,
          genres: metadata.genres,
          tags: metadata.tags,
          totalBookCount: 1,
          created: series.metadata?.created,
          status: series.metadata?.status ?? SeriesStatus.ongoing.rawValue
        )
        series.updateMetadata(renamed, raw: nil)
        try series.save(db)
      }

      if var file = try LocalBookFile.fetchOne(
        db, key: ["instance_id": instanceId, "book_id": bookId])
      {
        file.fileSize = fileSize
        file.fileMtime = fileMtime
        file.partialHash = partialHash
        file.fullHash = fullHash
        if let fileInode {
          file.fileInode = fileInode
        }
        try file.save(db)
      }
      // A standalone EPUB edited in place to add series metadata regroups.
      try regroupBookIntoMetadataSeries(
        db: db, instanceId: instanceId, bookId: bookId, metadata: metadata)
      _ = try refreshLocalLibraryMetrics(
        db: db, instanceId: instanceId, libraryId: book.libraryId)
    }
  }

  /// Applies a batch of moves/renames atomically. Unmatched displaced books
  /// (whose former paths were taken over by another book) are deleted when
  /// clean, or parked at `\u{1}displaced/<bookId>` when a scan had read
  /// failures so a later clean scan can re-match or prune them. Every
  /// relocated row is parked at a unique `\u{1}relink/<bookId>` sentinel
  /// before final paths are written so swaps and overwrite-moves never
  /// violate UNIQUE(instance_id, relative_path). Empty series are swept only
  /// after the whole batch settles, keeping series claimed by deferred
  /// adoptions (`retainingSeriesIds`) alive.
  @discardableResult
  func applyLocalBookRelocations(
    _ moves: [LocalBookRelocation],
    deletingBookIds: [String],
    parkingBookIds: [String] = [],
    retainingSeriesIds: Set<String> = [],
    instanceId: String
  ) throws -> Set<String> {
    guard !moves.isEmpty || !deletingBookIds.isEmpty || !parkingBookIds.isEmpty else { return [] }
    return try write { db in
      var appliedMoveIds = Set<String>()
      var affectedOldSeriesIds = Set<String>()
      for bookId in deletingBookIds {
        if let book = try KomgaBook.fetchOne(
          db, key: CompositeID.generate(instanceId: instanceId, id: bookId))
        {
          affectedOldSeriesIds.insert(book.seriesId)
        }
        _ = try deleteLocalBook(
          db: db, instanceId: instanceId, bookId: bookId, pruneEmptySeries: false)
      }
      for bookId in parkingBookIds {
        guard
          var file = try LocalBookFile.fetchOne(
            db, key: ["instance_id": instanceId, "book_id": bookId])
        else { continue }
        file.relativePath = "\u{1}displaced/\(bookId)"
        try file.save(db)
      }
      for move in moves {
        guard
          var file = try LocalBookFile.fetchOne(
            db, key: ["instance_id": instanceId, "book_id": move.bookId])
        else { continue }
        guard
          let book = try KomgaBook.fetchOne(
            db, key: CompositeID.generate(instanceId: instanceId, id: move.bookId))
        else {
          // Self-heal an orphaned file mapping rather than aborting every scan.
          try LocalBookFile.deleteOne(
            db, key: ["instance_id": instanceId, "book_id": move.bookId])
          continue
        }
        affectedOldSeriesIds.insert(book.seriesId)
        file.relativePath = "\u{1}relink/\(move.bookId)"
        try file.save(db)
      }
      for move in moves {
        try updateLocalBookLocation(
          db: db,
          instanceId: instanceId,
          bookId: move.bookId,
          newRelativePath: move.newRelativePath,
          newSeriesId: move.newSeriesId,
          newSeriesName: move.newSeriesName,
          metadataSeriesTitle: move.metadataSeriesTitle,
          number: move.number,
          fileMtime: move.fileMtime,
          fileInode: move.fileInode,
          pruneEmptySeries: false
        )
        appliedMoveIds.insert(move.bookId)
      }
      for seriesId in affectedOldSeriesIds {
        let remainingBooks =
          try KomgaBook
          .filter(Column("instance_id") == instanceId && Column("series_id") == seriesId)
          .fetchCount(db)
        if retainingSeriesIds.contains(seriesId) || remainingBooks > 0 {
          try refreshLocalSeriesMetrics(db: db, instanceId: instanceId, seriesId: seriesId)
        } else {
          try KomgaSeries.deleteOne(
            db, key: CompositeID.generate(instanceId: instanceId, id: seriesId))
          try LocalSeriesSource
            .filter(Column("instance_id") == instanceId && Column("series_id") == seriesId)
            .deleteAll(db)
        }
      }
      return appliedMoveIds
    }
  }

  /// Removes a local series shell (and its source mapping) if no books
  /// reference it anymore, e.g. after a retained deferred adoption failed.
  func deleteLocalSeriesIfEmpty(instanceId: String, seriesId: String) async {
    try? write { db in
      guard
        try KomgaBook
          .filter(Column("instance_id") == instanceId && Column("series_id") == seriesId)
          .fetchCount(db) == 0
      else { return }
      try KomgaSeries.deleteOne(
        db, key: CompositeID.generate(instanceId: instanceId, id: seriesId))
      try LocalSeriesSource
        .filter(Column("instance_id") == instanceId && Column("series_id") == seriesId)
        .deleteAll(db)
    }
  }

  private func updateLocalBookLocation(
    db: Database,
    instanceId: String,
    bookId: String,
    newRelativePath: String,
    newSeriesId: String?,
    newSeriesName: String?,
    metadataSeriesTitle: String?,
    number: Double?,
    fileMtime: Date?,
    fileInode: Int64?,
    pruneEmptySeries: Bool = true
  ) throws {
    guard
      var file = try LocalBookFile.fetchOne(
        db, key: ["instance_id": instanceId, "book_id": bookId])
    else { return }
    guard
      let existingBook = try KomgaBook.fetchOne(
        db, key: CompositeID.generate(instanceId: instanceId, id: bookId))
    else {
      throw AppErrorType.missingRequiredData(message: "Local book record is missing.")
    }
    guard
      try KomgaLibrary
        .filter(Column("instance_id") == instanceId && Column("library_id") == existingBook.libraryId)
        .fetchCount(db) > 0
    else {
      throw AppErrorType.missingRequiredData(message: "Local library no longer exists.")
    }

    let oldSeriesId = existingBook.seriesId
    var resolvedMetadataSeriesId: String?
    if let metadataSeriesTitle, !metadataSeriesTitle.isEmpty {
      resolvedMetadataSeriesId = try resolveMetadataSeriesId(
        db: db, instanceId: instanceId, libraryId: existingBook.libraryId, title: metadataSeriesTitle)
    }
    let targetSeriesId = newSeriesId ?? resolvedMetadataSeriesId ?? existingBook.seriesId
    let isOneshot = targetSeriesId == bookId
    let resolvedSeriesName =
      isOneshot
      ? (existingBook.metadata?.title ?? existingBook.name)
      : (metadataSeriesTitle ?? newSeriesName ?? existingBook.seriesTitle)

    file.relativePath = newRelativePath
    file.fileMtime = fileMtime
    if let fileInode {
      file.fileInode = fileInode
    }
    try file.save(db)

    let localURL = "local://\(newRelativePath)"
    var book = existingBook
    book.url = localURL
    book.seriesId = targetSeriesId
    book.oneshot = isOneshot
    book.seriesTitle = resolvedSeriesName
    if let number {
      book.number = number
      let existingMetadata = book.metadata
      let numberString: String
      if let intValue = Int(exactly: number) {
        numberString = String(intValue)
      } else {
        numberString = String(number)
      }
      book.updateMetadata(
        BookMetadata(
          created: existingMetadata?.created ?? Date().ISO8601Format(),
          lastModified: Date().ISO8601Format(),
          title: existingMetadata?.title ?? book.name,
          titleLock: existingMetadata?.titleLock,
          summary: existingMetadata?.summary,
          summaryLock: existingMetadata?.summaryLock,
          number: numberString,
          numberLock: existingMetadata?.numberLock,
          numberSort: number,
          numberSortLock: existingMetadata?.numberSortLock,
          releaseDate: existingMetadata?.releaseDate,
          releaseDateLock: existingMetadata?.releaseDateLock,
          authors: existingMetadata?.authors,
          authorsLock: existingMetadata?.authorsLock,
          notableEntities: existingMetadata?.notableEntities,
          notableEntitiesLock: existingMetadata?.notableEntitiesLock,
          tags: existingMetadata?.tags,
          tagsLock: existingMetadata?.tagsLock,
          isbn: existingMetadata?.isbn,
          isbnLock: existingMetadata?.isbnLock,
          links: existingMetadata?.links,
          linksLock: existingMetadata?.linksLock
        ),
        raw: nil
      )
    }
    try book.save(db)

    let targetKey = CompositeID.generate(instanceId: instanceId, id: targetSeriesId)
    if var series = try KomgaSeries.fetchOne(db, key: targetKey) {
      series.lastModified = Date()
      try series.save(db)
    } else {
      let now = Date()
      var shell = KomgaSeries(
        seriesId: targetSeriesId,
        libraryId: existingBook.libraryId,
        instanceId: instanceId,
        name: resolvedSeriesName,
        url: isOneshot
          ? localURL
          : "local-folder://\(existingBook.libraryId)/\(resolvedMetadataSeriesId != nil ? "series:\(resolvedSeriesName)" : (newSeriesName ?? resolvedSeriesName))",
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
      shell.metaTitle = resolvedSeriesName
      shell.metaTitleSort = resolvedSeriesName
      shell.updateMetadata(
        LocalCatalogWriter.makeSeriesMetadata(
          title: resolvedSeriesName,
          summary: nil,
          readingDirection: nil,
          publisher: nil,
          language: nil,
          genres: [],
          tags: [],
          totalBookCount: isOneshot ? 1 : nil
        ),
        raw: nil
      )
      try shell.save(db)
    }

    if oldSeriesId != targetSeriesId {
      if pruneEmptySeries,
        try KomgaBook
          .filter(Column("instance_id") == instanceId && Column("series_id") == oldSeriesId)
          .fetchCount(db) == 0
      {
        try KomgaSeries.deleteOne(
          db, key: CompositeID.generate(instanceId: instanceId, id: oldSeriesId))
        try LocalSeriesSource
          .filter(Column("instance_id") == instanceId && Column("series_id") == oldSeriesId)
          .deleteAll(db)
      } else {
        try refreshLocalSeriesMetrics(db: db, instanceId: instanceId, seriesId: oldSeriesId)
      }
    }
    try refreshLocalSeriesMetrics(db: db, instanceId: instanceId, seriesId: targetSeriesId)
  }

  /// Saves a local book and its catalog rows. When `stagingURL` and
  /// `destination` are provided, the staged file is moved into place inside
  /// the same write transaction so a committed mapping never points at a
  /// missing file (and a failed write rolls the move back).
  @discardableResult
  func saveLocalBook(
    book: KomgaBook,
    series: KomgaSeries,
    file: LocalBookFile,
    metadataSeriesTitle: String? = nil,
    extractedMetadata: ExtractedLocalBookMetadata? = nil,
    stagingURL: URL? = nil,
    destination: URL? = nil
  ) throws -> String {
    try write { db in
      if let stagingURL, let destination {
        guard !FileManager.default.fileExists(atPath: destination.path) else {
          throw AppErrorType.operationFailed(
            message: "Destination already exists: \(destination.lastPathComponent)")
        }
        try FileManager.default.moveItem(at: stagingURL, to: destination)
      }
      do {
        guard
          try KomgaLibrary
            .filter(Column("instance_id") == file.instanceId && Column("library_id") == file.libraryId)
            .fetchCount(db) > 0
        else {
          throw AppErrorType.missingRequiredData(message: "Local library no longer exists.")
        }
        var series = series
        var book = book
        var file = file
        let oldSeriesId =
          try KomgaBook.fetchOne(
            db, key: CompositeID.generate(instanceId: file.instanceId, id: book.bookId))?.seriesId
          ?? book.seriesId

        if let metadataSeriesTitle, !metadataSeriesTitle.isEmpty {
          let resolvedId = try resolveMetadataSeriesId(
            db: db, instanceId: file.instanceId, libraryId: file.libraryId, title: metadataSeriesTitle)
          if resolvedId != book.seriesId {
            book.seriesId = resolvedId
            book.oneshot = false
            book.seriesTitle = metadataSeriesTitle
            series.id = CompositeID.generate(instanceId: series.instanceId, id: resolvedId)
            series.seriesId = resolvedId
            series.name = metadataSeriesTitle
            series.oneshot = false
            series.url = "local-folder://\(file.libraryId)/series:\(metadataSeriesTitle)"
            series.updateMetadata(
              LocalCatalogWriter.makeSeriesMetadata(
                title: metadataSeriesTitle,
                summary: nil,
                readingDirection: extractedMetadata?.readingDirection,
                publisher: extractedMetadata?.publisher,
                language: extractedMetadata?.language,
                genres: extractedMetadata?.genres ?? [],
                tags: extractedMetadata?.tags ?? [],
                totalBookCount: nil
              ),
              raw: nil
            )
          }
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
        try refreshLocalSeriesMetrics(db: db, instanceId: file.instanceId, seriesId: book.seriesId)
        if oldSeriesId != book.seriesId {
          if try KomgaBook
            .filter(Column("instance_id") == file.instanceId && Column("series_id") == oldSeriesId)
            .fetchCount(db) == 0
          {
            try KomgaSeries.deleteOne(
              db, key: CompositeID.generate(instanceId: file.instanceId, id: oldSeriesId))
            try LocalSeriesSource
              .filter(
                Column("instance_id") == file.instanceId && Column("series_id") == oldSeriesId
              )
              .deleteAll(db)
          } else {
            try refreshLocalSeriesMetrics(db: db, instanceId: file.instanceId, seriesId: oldSeriesId)
          }
        }
        _ = try refreshLocalLibraryMetrics(
          db: db, instanceId: file.instanceId, libraryId: file.libraryId)
        return book.seriesId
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
      try deleteLocalBook(
        db: db, instanceId: instanceId, bookId: bookId, expectedRelativePath: expectedRelativePath)
    }
  }

  @discardableResult
  private func deleteLocalBook(
    db: Database,
    instanceId: String,
    bookId: String,
    expectedRelativePath: String? = nil,
    pruneEmptySeries: Bool = true
  ) throws -> LocalBookFile? {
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
      if pruneEmptySeries, remaining == 0 {
        let seriesCompositeId = CompositeID.generate(
          instanceId: instanceId, id: book.seriesId)
        try KomgaSeries.deleteOne(db, key: seriesCompositeId)
        try LocalSeriesSource
          .filter(Column("instance_id") == instanceId && Column("series_id") == book.seriesId)
          .deleteAll(db)
      } else {
        try refreshLocalSeriesMetrics(db: db, instanceId: instanceId, seriesId: book.seriesId)
      }
    }

    _ = try refreshLocalLibraryMetrics(
      db: db, instanceId: instanceId, libraryId: file.libraryId)
    return file
  }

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
