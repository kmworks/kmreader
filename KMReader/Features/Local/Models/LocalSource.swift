//
// LocalSource.swift
//
//

import Foundation

/// A local library root bound 1:1 to a `KomgaLibrary` in the local instance.
nonisolated struct LocalSource: Codable, Equatable, Sendable {
  var instanceId: String
  var libraryId: String
  var kind: LocalSourceKind
  var bookmarkData: Data?
  var displayPath: String?
  var lastScannedAt: Date?
  var createdAt: Date

  init(
    instanceId: String,
    libraryId: String,
    kind: LocalSourceKind,
    bookmarkData: Data? = nil,
    displayPath: String? = nil,
    lastScannedAt: Date? = nil,
    createdAt: Date = Date()
  ) {
    self.instanceId = instanceId
    self.libraryId = libraryId
    self.kind = kind
    self.bookmarkData = bookmarkData
    self.displayPath = displayPath
    self.lastScannedAt = lastScannedAt
    self.createdAt = createdAt
  }
}
