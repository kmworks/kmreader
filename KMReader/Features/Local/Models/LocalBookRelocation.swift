//
// LocalBookRelocation.swift
//
//

import Foundation

/// A pending move/rename of an existing local book to a new relative path.
nonisolated struct LocalBookRelocation: Sendable {
  let bookId: String
  let newRelativePath: String
  let newSeriesId: String?
  let newSeriesName: String?
  let metadataSeriesTitle: String?
  let extractedMetadata: ExtractedLocalBookMetadata?
  let number: Double?
  let fileMtime: Date?
  let fileInode: Int64?
}
