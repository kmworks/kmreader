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
    seriesSource: LocalSeriesSource? = nil,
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
      numberString =
        resolvedNumber == resolvedNumber.rounded()
        ? String(Int(resolvedNumber))
        : String(resolvedNumber)
    }
    let numberSort = number ?? metadata.numberSort ?? 1
    let resolvedSeriesTitle = seriesName ?? metadata.seriesTitle ?? metadata.title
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

    let seriesMetadata = SeriesMetadata(
      status: SeriesStatus.ongoing.rawValue,
      statusLock: nil,
      created: now.ISO8601Format(),
      lastModified: now.ISO8601Format(),
      title: resolvedSeriesTitle,
      titleLock: nil,
      titleSort: resolvedSeriesTitle,
      titleSortLock: nil,
      summary: isOneshot ? metadata.summary : nil,
      summaryLock: nil,
      readingDirection: metadata.readingDirection,
      readingDirectionLock: nil,
      publisher: metadata.publisher,
      publisherLock: nil,
      ageRating: nil,
      ageRatingLock: nil,
      language: metadata.language,
      languageLock: nil,
      genres: metadata.genres.isEmpty ? nil : metadata.genres,
      genresLock: nil,
      tags: metadata.tags.isEmpty ? nil : metadata.tags,
      tagsLock: nil,
      totalBookCount: isOneshot ? 1 : nil,
      totalBookCountLock: nil,
      sharingLabels: nil,
      sharingLabelsLock: nil,
      links: nil,
      linksLock: nil,
      alternateTitles: nil,
      alternateTitlesLock: nil
    )

    let booksMetadata = SeriesBooksMetadata(
      created: now.ISO8601Format(),
      lastModified: now.ISO8601Format(),
      authors: metadata.authors.isEmpty ? nil : metadata.authors,
      notableEntities: nil,
      tags: metadata.tags.isEmpty ? nil : metadata.tags,
      releaseDate: nil,
      summary: metadata.summary,
      summaryNumber: isOneshot ? numberString : nil
    )

    let media = Media(
      status: .ready,
      mediaType: metadata.mediaType,
      pagesCount: pagesCount,
      mediaProfile: metadata.mediaProfile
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
      url: isOneshot ? "local://\(relativePath)" : "local-folder://\(libraryId)",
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
      sourceLibraryId: libraryId,
      relativePath: relativePath,
      fileSize: fileSize,
      fileMtime: fileMtime,
      partialHash: partialHash,
      fullHash: fullHash
    )

    try await database.saveLocalBook(
      book: book,
      series: series,
      file: localFile,
      seriesSource: seriesSource,
      stagingURL: stagingURL,
      destination: destination
    )
    return book.toBook()
  }
}
