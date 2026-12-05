//
// LocalSeriesSource.swift
//
//

import Foundation

/// Maps a local multi-book series to its subfolder inside a linked folder
/// library so folder renames preserve series identity and metadata.
nonisolated struct LocalSeriesSource: Codable, Equatable, Sendable {
  var instanceId: String
  var seriesId: String
  var libraryId: String
  var relativePath: String
  var createdAt: Date

  init(
    instanceId: String,
    seriesId: String,
    libraryId: String,
    relativePath: String,
    createdAt: Date = Date()
  ) {
    self.instanceId = instanceId
    self.seriesId = seriesId
    self.libraryId = libraryId
    self.relativePath = relativePath
    self.createdAt = createdAt
  }
}
