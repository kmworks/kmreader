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
}
