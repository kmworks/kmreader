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
  /// Display label from the file's own metadata (e.g. ComicInfo `1.MU` or `003`),
  /// kept verbatim like on import instead of being rebuilt from `number`.
  let numberLabel: String?
  let fileMtime: Date?
  let fileInode: Int64?
}
