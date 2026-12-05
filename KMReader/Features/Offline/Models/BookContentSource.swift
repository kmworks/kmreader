//
// BookContentSource.swift
//
//

import Foundation

/// Where a locally readable book's files live, and who owns the original file.
nonisolated enum BookContentSource: Sendable, Equatable {
  /// Server book downloaded into `OfflineBooks/<instanceId>/<bookId>/`.
  case downloaded(bookDirectory: URL)
  /// User-owned file copied into the app's managed local library.
  case localManaged(file: URL, derivedDirectory: URL)
  /// User-owned file referenced in place through a linked-folder bookmark.
  case localLinked(sourceID: String, file: URL, derivedDirectory: URL)

  /// Directory holding extracted pages, WebPub resources, and PDF derivatives.
  var derivedDirectory: URL {
    switch self {
    case .downloaded(let bookDirectory):
      return bookDirectory
    case .localManaged(_, let derivedDirectory), .localLinked(_, _, let derivedDirectory):
      return derivedDirectory
    }
  }

  /// Original file for local books; nil for server downloads (which may hold an archive).
  var localOriginalFileURL: URL? {
    switch self {
    case .downloaded:
      return nil
    case .localManaged(let file, _), .localLinked(_, let file, _):
      return file
    }
  }

  /// Only download artifacts may be deleted after WebPub extraction or on corruption.
  var ownsSourceFile: Bool {
    if case .downloaded = self { return true }
    return false
  }
}
