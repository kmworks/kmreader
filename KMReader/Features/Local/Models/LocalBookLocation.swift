//
// LocalBookLocation.swift
//
//

import Foundation

/// Canonical on-disk location of a server-less local book.
nonisolated enum LocalBookLocation: Equatable, Sendable {
  case managed(relativePath: String)
  case linked(libraryId: String, pathInFolder: String)

  /// Parses a `local_book_files.relative_path` value for `libraryId`.
  /// Linked mappings are stored as `<libraryId>/<pathInFolder>`; managed
  /// mappings store the bare filename inside `Documents/LocalLibrary/`.
  static func from(relativePath: String, libraryId: String) -> LocalBookLocation {
    guard libraryId != LocalInstance.defaultLibraryId else {
      return .managed(relativePath: relativePath)
    }
    return .linked(
      libraryId: libraryId,
      pathInFolder: pathInFolder(relativePath: relativePath, libraryId: libraryId)
    )
  }

  static func pathInFolder(relativePath: String, libraryId: String) -> String {
    let prefix = "\(libraryId)/"
    guard relativePath.hasPrefix(prefix) else { return relativePath }
    return String(relativePath.dropFirst(prefix.count))
  }

  var relativePath: String {
    switch self {
    case .managed(let relativePath):
      return relativePath
    case .linked(let libraryId, let pathInFolder):
      return "\(libraryId)/\(pathInFolder)"
    }
  }

  var isLinked: Bool {
    if case .linked = self { return true }
    return false
  }

  /// Resolves the original file URL without checking existence.
  func unresolvedFileURL(linkedRoot: URL?) -> URL? {
    switch self {
    case .managed(let relativePath):
      return BookStorageLayout.localLibraryDirectoryURL()
        .appendingPathComponent(relativePath, isDirectory: false)
    case .linked(_, let pathInFolder):
      return linkedRoot?.appendingPathComponent(pathInFolder, isDirectory: false)
    }
  }
}
