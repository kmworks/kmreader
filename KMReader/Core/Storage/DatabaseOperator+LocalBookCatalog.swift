//
// DatabaseOperator+LocalBookCatalog.swift
//
//

import Foundation
import GRDB

extension DatabaseOperator {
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
  ) throws -> (seriesId: String, listChanges: LocalListChanges) {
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
        var listChanges = LocalListChanges()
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
            listChanges.merge(
              try pruneLocalListMemberships(
                db: db, instanceId: file.instanceId, bookIds: [], seriesIds: [oldSeriesId]))
          } else {
            try refreshLocalSeriesMetrics(db: db, instanceId: file.instanceId, seriesId: oldSeriesId)
          }
        }
        if let extractedMetadata {
          let changed = try applyLocalComicInfoLists(
            db: db,
            instanceId: file.instanceId,
            libraryId: file.libraryId,
            bookId: book.bookId,
            seriesId: book.seriesId,
            collections: extractedMetadata.collections,
            readLists: extractedMetadata.readLists
          )
          listChanges.merge(collectionIds: changed.collectionIds, readListIds: changed.readListIds)
        }
        _ = try refreshLocalLibraryMetrics(
          db: db, instanceId: file.instanceId, libraryId: file.libraryId)
        return (book.seriesId, listChanges)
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
  ) throws -> LocalListChanges {
    try write { db in
      let key = CompositeID.generate(instanceId: instanceId, id: bookId)
      guard var book = try KomgaBook.fetchOne(db, key: key) else {
        return LocalListChanges()
      }
      let now = Date()
      let formattedSize = ByteCountFormatter.string(fromByteCount: fileSize, countStyle: .file)
      let pagesCount =
        metadata.pages.isEmpty
        ? (metadata.webPubManifest?.readingOrder.count ?? 0)
        : metadata.pages.count
      let divinaCompatibilityChanged =
        (book.media?.epubDivinaCompatible ?? false) != (metadata.epubDivinaCompatible ?? false)

      book.sizeBytes = fileSize
      book.size = formattedSize
      book.lastModified = now
      book.updateMedia(
        Media(
          status: .ready,
          mediaType: metadata.mediaType,
          pagesCount: pagesCount,
          mediaProfile: metadata.mediaProfile,
          epubDivinaCompatible: metadata.epubDivinaCompatible
        ),
        raw: nil
      )
      if let bookMetadata = book.metadata {
        book.updateMetadata(
          bookMetadata.updating(
            lastModified: now.ISO8601Format(),
            title: metadata.title,
            summary: metadata.summary,
            authors: metadata.authors.isEmpty ? nil : metadata.authors,
            tags: metadata.tags.isEmpty ? nil : metadata.tags
          ),
          raw: nil
        )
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
      if metadata.webPubManifest != nil,
        divinaCompatibilityChanged || oldManifestRaw != book.webPubManifestRaw
      {
        try db.execute(
          sql: "DELETE FROM epub_local_positions WHERE instance_id = ? AND book_id = ?",
          arguments: [instanceId, bookId]
        )
        book.epubProgressionRaw = nil
      }
      try save(book, db: db)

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
      try refreshLocalSeriesReadingDirection(db: db, instanceId: instanceId, seriesId: book.seriesId)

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
      var listChanges = LocalListChanges()
      if let regroupedLists = try regroupBookIntoMetadataSeries(
        db: db, instanceId: instanceId, bookId: bookId, metadata: metadata)
      {
        listChanges.merge(regroupedLists)
      }
      let changedLists = try applyLocalComicInfoLists(
        db: db,
        instanceId: instanceId,
        libraryId: book.libraryId,
        bookId: book.bookId,
        seriesId: book.seriesId,
        collections: metadata.collections,
        readLists: metadata.readLists
      )
      listChanges.merge(
        collectionIds: changedLists.collectionIds, readListIds: changedLists.readListIds)
      _ = try refreshLocalLibraryMetrics(
        db: db, instanceId: instanceId, libraryId: book.libraryId)
      return listChanges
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
    instanceId: String,
    libraryId: String,
    listChanges: inout LocalListChanges
  ) throws -> Set<String> {
    guard !moves.isEmpty || !deletingBookIds.isEmpty || !parkingBookIds.isEmpty else { return [] }
    var sweptChanges = LocalListChanges()
    defer { listChanges.merge(sweptChanges) }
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
          extractedMetadata: move.extractedMetadata,
          number: move.number,
          numberLabel: move.numberLabel,
          fileMtime: move.fileMtime,
          fileInode: move.fileInode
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
          sweptChanges.merge(
            try pruneLocalListMemberships(
              db: db, instanceId: instanceId, bookIds: [], seriesIds: [seriesId]))
        }
      }
      _ = try refreshLocalLibraryMetrics(db: db, instanceId: instanceId, libraryId: libraryId)
      return appliedMoveIds
    }
  }

  /// Removes a local series shell (and its source mapping) if no books
  /// reference it anymore, e.g. after a retained deferred adoption failed.
  func deleteLocalSeriesIfEmpty(
    instanceId: String,
    libraryId: String,
    seriesId: String,
    listChanges: inout LocalListChanges
  ) throws {
    var sweptChanges = LocalListChanges()
    defer { listChanges.merge(sweptChanges) }
    try write { db in
      guard
        try KomgaBook
          .filter(Column("instance_id") == instanceId && Column("series_id") == seriesId)
          .fetchCount(db) == 0,
        try KomgaSeries.deleteOne(
          db, key: CompositeID.generate(instanceId: instanceId, id: seriesId))
      else { return }
      try LocalSeriesSource
        .filter(Column("instance_id") == instanceId && Column("series_id") == seriesId)
        .deleteAll(db)
      sweptChanges.merge(
        try pruneLocalListMemberships(
          db: db, instanceId: instanceId, bookIds: [], seriesIds: [seriesId]))
      _ = try refreshLocalLibraryMetrics(db: db, instanceId: instanceId, libraryId: libraryId)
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
    extractedMetadata: ExtractedLocalBookMetadata? = nil,
    number: Double?,
    numberLabel: String? = nil,
    fileMtime: Date?,
    fileInode: Int64?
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
      let numberString: String
      if let numberLabel {
        numberString = numberLabel
      } else if let intValue = Int(exactly: number) {
        numberString = String(intValue)
      } else {
        numberString = String(number)
      }
      let updatedMetadata =
        book.metadata?
        .updating(
          lastModified: Date().ISO8601Format(),
          number: numberString,
          numberSort: number
        )
        ?? BookMetadata(
          created: Date().ISO8601Format(),
          lastModified: Date().ISO8601Format(),
          title: book.name,
          titleLock: nil,
          summary: nil,
          summaryLock: nil,
          number: numberString,
          numberLock: nil,
          numberSort: number,
          numberSortLock: nil,
          releaseDate: nil,
          releaseDateLock: nil,
          authors: nil,
          authorsLock: nil,
          notableEntities: nil,
          notableEntitiesLock: nil,
          tags: nil,
          tagsLock: nil,
          isbn: nil,
          isbnLock: nil,
          links: nil,
          linksLock: nil
        )
      book.updateMetadata(updatedMetadata, raw: nil)
    }
    try book.save(db)

    let targetKey = CompositeID.generate(instanceId: instanceId, id: targetSeriesId)
    if var series = try KomgaSeries.fetchOne(db, key: targetKey) {
      series.lastModified = Date()
      if isOneshot, let metadata = series.metadata {
        series.name = resolvedSeriesName
        series.url = localURL
        series.updateMetadata(
          LocalCatalogWriter.makeSeriesMetadata(
            title: resolvedSeriesName,
            summary: extractedMetadata?.summary ?? metadata.summary,
            readingDirection: extractedMetadata?.readingDirection ?? metadata.readingDirection,
            publisher: extractedMetadata?.publisher ?? metadata.publisher,
            language: extractedMetadata?.language ?? metadata.language,
            genres: extractedMetadata?.genres ?? metadata.genres ?? [],
            tags: extractedMetadata?.tags ?? metadata.tags ?? [],
            totalBookCount: 1,
            created: metadata.created,
            status: metadata.status ?? SeriesStatus.ongoing.rawValue
          ),
          raw: nil
        )
        series.updateBooksMetadata(
          LocalCatalogWriter.makeOneshotBooksMetadata(
            bookMetadata: book.metadata,
            extractedMetadata: extractedMetadata,
            created: series.booksMetadata?.created
          ),
          raw: nil
        )
      }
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
          summary: isOneshot ? extractedMetadata?.summary : nil,
          readingDirection: extractedMetadata?.readingDirection,
          publisher: extractedMetadata?.publisher,
          language: extractedMetadata?.language,
          genres: extractedMetadata?.genres ?? [],
          tags: extractedMetadata?.tags ?? [],
          totalBookCount: isOneshot ? 1 : nil
        ),
        raw: nil
      )
      if isOneshot {
        shell.updateBooksMetadata(
          LocalCatalogWriter.makeOneshotBooksMetadata(
            bookMetadata: book.metadata,
            extractedMetadata: extractedMetadata
          ),
          raw: nil
        )
      }
      try shell.save(db)
    }

    try refreshLocalSeriesMetrics(db: db, instanceId: instanceId, seriesId: targetSeriesId)
  }

  /// Deletes a local book's database rows and refreshes library metrics.
  /// When `expectedRelativePath` is given, refuses to delete a row that has
  /// been re-linked to a different file since the caller's snapshot.
  /// Returns the file mapping so the caller can remove managed files on disk.
  func deleteLocalBook(
    instanceId: String,
    bookId: String,
    expectedRelativePath: String? = nil
  ) throws -> (file: LocalBookFile?, listChanges: LocalListChanges) {
    try write { db in
      try deleteLocalBook(
        db: db,
        instanceId: instanceId,
        bookId: bookId,
        expectedRelativePath: expectedRelativePath
      )
    }
  }

  @discardableResult
  private func deleteLocalBook(
    db: Database,
    instanceId: String,
    bookId: String,
    expectedRelativePath: String? = nil,
    pruneEmptySeries: Bool = true
  ) throws -> (file: LocalBookFile?, listChanges: LocalListChanges) {
    guard
      let file = try LocalBookFile.fetchOne(
        db, key: ["instance_id": instanceId, "book_id": bookId]),
      expectedRelativePath == nil || file.relativePath == expectedRelativePath
    else { return (nil, LocalListChanges()) }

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

    let listChanges = try pruneLocalListMemberships(
      db: db,
      instanceId: instanceId,
      bookIds: [bookId],
      seriesIds: book.map { [$0.seriesId] } ?? []
    )
    _ = try refreshLocalLibraryMetrics(
      db: db, instanceId: instanceId, libraryId: file.libraryId)
    return (file, listChanges)
  }
}
