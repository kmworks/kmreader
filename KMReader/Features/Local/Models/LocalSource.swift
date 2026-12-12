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
  var oneshotsDirectory: String?
  var importComicInfoCollections: Bool
  var importComicInfoReadLists: Bool
  var createdAt: Date

  init(
    instanceId: String,
    libraryId: String,
    kind: LocalSourceKind,
    bookmarkData: Data? = nil,
    displayPath: String? = nil,
    lastScannedAt: Date? = nil,
    oneshotsDirectory: String? = nil,
    importComicInfoCollections: Bool = true,
    importComicInfoReadLists: Bool = true,
    createdAt: Date = Date()
  ) {
    self.instanceId = instanceId
    self.libraryId = libraryId
    self.kind = kind
    self.bookmarkData = bookmarkData
    self.displayPath = displayPath
    self.lastScannedAt = lastScannedAt
    self.oneshotsDirectory = oneshotsDirectory
    self.importComicInfoCollections = importComicInfoCollections
    self.importComicInfoReadLists = importComicInfoReadLists
    self.createdAt = createdAt
  }
}
