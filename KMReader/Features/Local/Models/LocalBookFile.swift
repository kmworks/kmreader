//
// LocalBookFile.swift
//
//

import Foundation

/// Local file mapping for a book in the local instance. `bookId` is the raw
/// Komga book ID (not the composite primary key), matching `epub_bookmarks`.
nonisolated struct LocalBookFile: Codable, Equatable, Sendable {
  var instanceId: String
  var bookId: String
  var libraryId: String
  var relativePath: String
  var fileSize: Int64
  var fileMtime: Date?
  var partialHash: String?
  var fullHash: String?
  var fileInode: Int64?

  init(
    instanceId: String,
    bookId: String,
    libraryId: String,
    relativePath: String,
    fileSize: Int64,
    fileMtime: Date? = nil,
    partialHash: String? = nil,
    fullHash: String? = nil,
    fileInode: Int64? = nil
  ) {
    self.instanceId = instanceId
    self.bookId = bookId
    self.libraryId = libraryId
    self.relativePath = relativePath
    self.fileSize = fileSize
    self.fileMtime = fileMtime
    self.partialHash = partialHash
    self.fullHash = fullHash
    self.fileInode = fileInode
  }
}
