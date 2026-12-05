//
// LocalCatalogWriter.swift
//
//

import Foundation

/// Writes server-less local books into the GRDB catalog projection directly,
/// without going through server DTO sync.
nonisolated enum LocalCatalogWriter {
  @discardableResult
  static func upsertOneshot(
    bookId: String,
    fileName: String,
    fileSize: Int64,
    fileMtime: Date?,
    relativePath: String,
    partialHash: String,
    fullHash: String,
    metadata: ExtractedLocalBookMetadata,
    stagingURL: URL? = nil,
    destination: URL? = nil
  ) async throws -> Book {
    let instanceId = LocalInstance.instanceId
    let libraryId = LocalInstance.defaultLibraryId
    let database = try await DatabaseOperator.database()

    guard
      await database.fetchLocalLibraryRecord(
        instanceId: instanceId, libraryId: libraryId) != nil
    else {
      throw AppErrorType.missingRequiredData(message: "Local library is not initialized.")
    }

    // Komga's native oneshot convention: seriesId == bookId.
    let seriesId = bookId
    let now = Date()
    let number = metadata.number ?? "1"
    let numberSort = metadata.numberSort ?? 1
    let seriesTitle = metadata.seriesTitle ?? metadata.title
    let formattedSize = ByteCountFormatter.string(fromByteCount: fileSize, countStyle: .file)

    let bookMetadata = BookMetadata(
      created: now.ISO8601Format(),
      lastModified: now.ISO8601Format(),
      title: metadata.title,
      titleLock: nil,
      summary: metadata.summary,
      summaryLock: nil,
      number: number,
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
      title: seriesTitle,
      titleLock: nil,
      titleSort: seriesTitle,
      titleSortLock: nil,
      summary: metadata.summary,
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
      totalBookCount: 1,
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
      summaryNumber: number
    )

    let media = Media(
      status: .ready,
      mediaType: metadata.mediaType,
      pagesCount: metadata.pages.count,
      mediaProfile: metadata.mediaProfile
    )

    var book = KomgaBook(
      bookId: bookId,
      seriesId: seriesId,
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
      oneshot: true,
      seriesTitle: seriesTitle
    )
    book.pages = metadata.pages
    book.tableOfContents = metadata.tableOfContents.isEmpty ? nil : metadata.tableOfContents

    let series = KomgaSeries(
      seriesId: seriesId,
      libraryId: libraryId,
      instanceId: instanceId,
      name: seriesTitle,
      url: "local://\(relativePath)",
      created: now,
      lastModified: now,
      booksCount: 1,
      booksReadCount: 0,
      booksUnreadCount: 1,
      booksInProgressCount: 0,
      metadata: seriesMetadata,
      booksMetadata: booksMetadata,
      isUnavailable: false,
      oneshot: true,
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
      stagingURL: stagingURL,
      destination: destination
    )

    return book.toBook()
  }
}
