//
// ExtractedLocalBookMetadata.swift
//
//

import Foundation

nonisolated struct ExtractedLocalBookMetadata: Sendable {
  var title: String
  var seriesTitle: String?
  var number: String?
  var numberSort: Double?
  var summary: String?
  var authors: [Author]
  var publisher: String?
  var genres: [String]
  var tags: [String]
  var language: String?
  var readingDirection: String?
  var mediaType: String
  var mediaProfile: MediaProfile
  var pages: [BookPage]
  var tableOfContents: [ReaderTOCEntry]
  var webPubManifest: WebPubPublication?
  var coverArchiveEntry: String?
  /// Non-nil for EPUBs analyzed with Komga's image-only page heuristic.
  var epubDivinaCompatible: Bool?
  /// EPUB-only series grouping title (Calibre / EPUB 3 collections).
  /// ComicInfo `<Series>` is display metadata and does not group root files.
  var seriesGroupingTitle: String?
  /// Collection names declared in ComicInfo (`<SeriesGroup>`, `<Collections>`).
  var collections: [String]
  /// Read lists declared in ComicInfo (`<AlternateSeries>`, `<StoryArc>`, `<ReadLists>`).
  var readLists: [LocalComicInfoReadListEntry]

  init(
    title: String,
    seriesTitle: String?,
    number: String?,
    numberSort: Double?,
    summary: String?,
    authors: [Author],
    publisher: String?,
    genres: [String],
    tags: [String],
    language: String?,
    readingDirection: String?,
    mediaType: String,
    mediaProfile: MediaProfile,
    pages: [BookPage],
    tableOfContents: [ReaderTOCEntry],
    webPubManifest: WebPubPublication? = nil,
    coverArchiveEntry: String? = nil,
    epubDivinaCompatible: Bool? = nil,
    seriesGroupingTitle: String? = nil,
    collections: [String] = [],
    readLists: [LocalComicInfoReadListEntry] = []
  ) {
    self.title = title
    self.seriesTitle = seriesTitle
    self.number = number
    self.numberSort = numberSort
    self.summary = summary
    self.authors = authors
    self.publisher = publisher
    self.genres = genres
    self.tags = tags
    self.language = language
    self.readingDirection = readingDirection
    self.mediaType = mediaType
    self.mediaProfile = mediaProfile
    self.pages = pages
    self.tableOfContents = tableOfContents
    self.webPubManifest = webPubManifest
    self.coverArchiveEntry = coverArchiveEntry
    self.epubDivinaCompatible = epubDivinaCompatible
    self.seriesGroupingTitle = seriesGroupingTitle
    self.collections = collections
    self.readLists = readLists
  }
}
