//
// LocalCatalogWriter.swift
//
//

import Foundation

/// Writes server-less local books into the GRDB catalog projection directly,
/// without going through server DTO sync.
nonisolated enum LocalCatalogWriter {
  @discardableResult
  static func upsertBook(
    bookId: String,
    libraryId: String = LocalInstance.defaultLibraryId,
    seriesId: String? = nil,
    seriesName: String? = nil,
    number: Double? = nil,
    fileName: String,
    fileSize: Int64,
    fileMtime: Date?,
    relativePath: String,
    partialHash: String,
    fullHash: String,
    metadata: ExtractedLocalBookMetadata,
    metadataSeriesTitle: String? = nil,
    fileInode: Int64? = nil,
    stagingURL: URL? = nil,
    destination: URL? = nil
  ) async throws -> Book {
    let instanceId = LocalInstance.instanceId
    let database = try await DatabaseOperator.database()

    guard
      await database.fetchLocalLibraryRecord(
        instanceId: instanceId, libraryId: libraryId) != nil
    else {
      throw AppErrorType.missingRequiredData(message: "Local library is not initialized.")
    }

    // Komga's native oneshot convention: seriesId == bookId.
    let isOneshot = seriesId == nil
    let resolvedSeriesId = seriesId ?? bookId
    let now = Date()
    let numberString: String
    if let metadataNumber = metadata.number {
      numberString = metadataNumber
    } else {
      let resolvedNumber = number ?? metadata.numberSort ?? 1
      if resolvedNumber == resolvedNumber.rounded(),
        let intValue = Int(exactly: resolvedNumber)
      {
        numberString = String(intValue)
      } else {
        numberString = String(resolvedNumber)
      }
    }
    let numberSort =
      metadataSeriesTitle != nil
      ? (metadata.numberSort ?? number ?? 1)
      : (number ?? metadata.numberSort ?? 1)
    let resolvedSeriesTitle = metadataSeriesTitle ?? seriesName ?? metadata.seriesTitle ?? metadata.title
    let formattedSize = ByteCountFormatter.string(fromByteCount: fileSize, countStyle: .file)
    let pagesCount =
      metadata.pages.isEmpty
      ? (metadata.webPubManifest?.readingOrder.count ?? 0)
      : metadata.pages.count

    let bookMetadata = BookMetadata(
      created: now.ISO8601Format(),
      lastModified: now.ISO8601Format(),
      title: metadata.title,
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

    let seriesMetadata = makeSeriesMetadata(
      title: resolvedSeriesTitle,
      summary: isOneshot ? metadata.summary : nil,
      readingDirection: metadata.readingDirection,
      publisher: metadata.publisher,
      language: metadata.language,
      genres: metadata.genres,
      tags: metadata.tags,
      totalBookCount: isOneshot ? 1 : nil
    )

    let booksMetadata: SeriesBooksMetadata
    if isOneshot {
      booksMetadata = makeOneshotBooksMetadata(
        bookMetadata: bookMetadata,
        extractedMetadata: metadata
      )
    } else {
      booksMetadata = SeriesBooksMetadata(
        created: now.ISO8601Format(),
        lastModified: now.ISO8601Format(),
        authors: metadata.authors.isEmpty ? nil : metadata.authors,
        notableEntities: nil,
        tags: metadata.tags.isEmpty ? nil : metadata.tags,
        releaseDate: nil,
        summary: metadata.summary,
        summaryNumber: nil
      )
    }

    let media = Media(
      status: .ready,
      mediaType: metadata.mediaType,
      pagesCount: pagesCount,
      mediaProfile: metadata.mediaProfile,
      epubDivinaCompatible: metadata.epubDivinaCompatible
    )

    var book = KomgaBook(
      bookId: bookId,
      seriesId: resolvedSeriesId,
      libraryId: libraryId,
      instanceId: instanceId,
      name: (fileName as NSString).deletingPathExtension,
      url: "local://\(relativePath)",
      number: numberSort,
      created: now,
      lastModified: now,
      sizeBytes: fileSize,
      size: formattedSize,
      media: media,
      metadata: bookMetadata,
      readProgress: nil,
      isUnavailable: false,
      oneshot: isOneshot,
      seriesTitle: resolvedSeriesTitle
    )
    book.pages = metadata.pages
    book.tableOfContents = metadata.tableOfContents.isEmpty ? nil : metadata.tableOfContents
    book.webPubManifestRaw = metadata.webPubManifest.flatMap { RawCodableStore.encode($0) }

    let series = KomgaSeries(
      seriesId: resolvedSeriesId,
      libraryId: libraryId,
      instanceId: instanceId,
      name: resolvedSeriesTitle,
      url: isOneshot
        ? "local://\(relativePath)"
        : "local-folder://\(libraryId)/\(resolvedSeriesTitle)",
      created: now,
      lastModified: now,
      booksCount: 1,
      booksReadCount: 0,
      booksUnreadCount: 1,
      booksInProgressCount: 0,
      metadata: seriesMetadata,
      booksMetadata: booksMetadata,
      isUnavailable: false,
      oneshot: isOneshot,
      downloadedBooks: 0,
      pendingBooks: 0,
      downloadedSize: 0
    )

    let localFile = LocalBookFile(
      instanceId: instanceId,
      bookId: bookId,
      libraryId: libraryId,
      relativePath: relativePath,
      fileSize: fileSize,
      fileMtime: fileMtime,
      partialHash: partialHash,
      fullHash: fullHash,
      fileInode: fileInode
    )

    let saved = try await database.saveLocalBook(
      book: book,
      series: series,
      file: localFile,
      metadataSeriesTitle: metadataSeriesTitle,
      extractedMetadata: metadata,
      stagingURL: stagingURL,
      destination: destination
    )
    book.seriesId = saved.seriesId
    await saved.listChanges.post()
    return book.toBook()
  }

  /// Aggregate book metadata for a oneshot series shell, mirrored from its
  /// single book (used on initial import and when regrouping into a oneshot).
  static func makeOneshotBooksMetadata(
    bookMetadata: BookMetadata?,
    extractedMetadata: ExtractedLocalBookMetadata?,
    created: String? = nil
  ) -> SeriesBooksMetadata {
    let now = Date().ISO8601Format()
    let authors = extractedMetadata?.authors ?? bookMetadata?.authors ?? []
    let tags = extractedMetadata?.tags ?? bookMetadata?.tags ?? []
    return SeriesBooksMetadata(
      created: created ?? now,
      lastModified: now,
      authors: authors.isEmpty ? nil : authors,
      notableEntities: bookMetadata?.notableEntities,
      tags: tags.isEmpty ? nil : tags,
      releaseDate: bookMetadata?.releaseDate,
      summary: extractedMetadata?.summary ?? bookMetadata?.summary,
      summaryNumber: bookMetadata?.number
    )
  }

  static func makeSeriesMetadata(
    title: String,
    summary: String?,
    readingDirection: String?,
    publisher: String?,
    language: String?,
    genres: [String],
    tags: [String],
    totalBookCount: Int?,
    created: String? = nil,
    status: String = SeriesStatus.ongoing.rawValue
  ) -> SeriesMetadata {
    let now = Date().ISO8601Format()
    return SeriesMetadata(
      status: status,
      statusLock: nil,
      created: created ?? now,
      lastModified: now,
      title: title,
      titleLock: nil,
      titleSort: title,
      titleSortLock: nil,
      summary: summary,
      summaryLock: nil,
      readingDirection: readingDirection,
      readingDirectionLock: nil,
      publisher: publisher,
      publisherLock: nil,
      ageRating: nil,
      ageRatingLock: nil,
      language: language,
      languageLock: nil,
      genres: genres.isEmpty ? nil : genres,
      genresLock: nil,
      tags: tags.isEmpty ? nil : tags,
      tagsLock: nil,
      totalBookCount: totalBookCount,
      totalBookCountLock: nil,
      sharingLabels: nil,
      sharingLabelsLock: nil,
      links: nil,
      linksLock: nil,
      alternateTitles: nil,
      alternateTitlesLock: nil
    )
  }
}
