//
// SeriesMetadata.swift
//
//

import Foundation

nonisolated struct SeriesMetadata: Codable, Equatable, Hashable, Sendable {
  static let empty = SeriesMetadata(
    status: nil,
    statusLock: nil,
    created: nil,
    lastModified: nil,
    title: "",
    titleLock: nil,
    titleSort: "",
    titleSortLock: nil,
    summary: nil,
    summaryLock: nil,
    readingDirection: nil,
    readingDirectionLock: nil,
    publisher: nil,
    publisherLock: nil,
    ageRating: nil,
    ageRatingLock: nil,
    language: nil,
    languageLock: nil,
    genres: nil,
    genresLock: nil,
    tags: nil,
    tagsLock: nil,
    totalBookCount: nil,
    totalBookCountLock: nil,
    sharingLabels: nil,
    sharingLabelsLock: nil,
    links: nil,
    linksLock: nil,
    alternateTitles: nil,
    alternateTitlesLock: nil
  )

  let status: String?
  let statusLock: Bool?
  let created: String?
  let lastModified: String?
  let title: String
  let titleLock: Bool?
  let titleSort: String
  let titleSortLock: Bool?
  let summary: String?
  let summaryLock: Bool?
  let readingDirection: String?
  let readingDirectionLock: Bool?
  let publisher: String?
  let publisherLock: Bool?
  let ageRating: Int?
  let ageRatingLock: Bool?
  let language: String?
  let languageLock: Bool?
  let genres: [String]?
  let genresLock: Bool?
  let tags: [String]?
  let tagsLock: Bool?
  let totalBookCount: Int?
  let totalBookCountLock: Bool?
  let sharingLabels: [String]?
  let sharingLabelsLock: Bool?
  let links: [WebLink]?
  let linksLock: Bool?
  let alternateTitles: [AlternateTitle]?
  let alternateTitlesLock: Bool?

  func updating(
    readingDirection: String?? = nil,
    lastModified: String? = nil
  ) -> SeriesMetadata {
    SeriesMetadata(
      status: status,
      statusLock: statusLock,
      created: created,
      lastModified: lastModified ?? self.lastModified,
      title: title,
      titleLock: titleLock,
      titleSort: titleSort,
      titleSortLock: titleSortLock,
      summary: summary,
      summaryLock: summaryLock,
      readingDirection: readingDirection ?? self.readingDirection,
      readingDirectionLock: readingDirectionLock,
      publisher: publisher,
      publisherLock: publisherLock,
      ageRating: ageRating,
      ageRatingLock: ageRatingLock,
      language: language,
      languageLock: languageLock,
      genres: genres,
      genresLock: genresLock,
      tags: tags,
      tagsLock: tagsLock,
      totalBookCount: totalBookCount,
      totalBookCountLock: totalBookCountLock,
      sharingLabels: sharingLabels,
      sharingLabelsLock: sharingLabelsLock,
      links: links,
      linksLock: linksLock,
      alternateTitles: alternateTitles,
      alternateTitlesLock: alternateTitlesLock
    )
  }
}
