//
// LocalFolderBookmarkService.swift
//
//

import Foundation

/// Creates and resolves security-scoped bookmarks for user-linked folders.
nonisolated enum LocalFolderBookmarkService {
  static func makeBookmark(for url: URL) throws -> Data {
    #if os(macOS)
      return try url.bookmarkData(
        options: [.withSecurityScope, .securityScopeAllowOnlyReadAccess],
        includingResourceValuesForKeys: nil,
        relativeTo: nil
      )
    #else
      return try url.bookmarkData(
        options: .minimalBookmark,
        includingResourceValuesForKeys: nil,
        relativeTo: nil
      )
    #endif
  }

  static func resolveBookmark(_ data: Data) throws -> (url: URL, isStale: Bool) {
    var isStale = false
    #if os(macOS)
      let options: URL.BookmarkResolutionOptions = .withSecurityScope
    #else
      let options: URL.BookmarkResolutionOptions = []
    #endif
    let url = try URL(
      resolvingBookmarkData: data,
      options: options,
      relativeTo: nil,
      bookmarkDataIsStale: &isStale
    )
    return (url, isStale)
  }
}
