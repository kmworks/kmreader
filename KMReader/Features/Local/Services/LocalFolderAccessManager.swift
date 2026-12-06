//
// LocalFolderAccessManager.swift
//
//

import Foundation

/// Holds resolved security-scoped root URLs for linked folder libraries while
/// the local session is active, refreshing stale bookmarks in GRDB and
/// balancing `start`/`stopAccessingSecurityScopedResource` per library.
actor LocalFolderAccessManager {
  static let shared = LocalFolderAccessManager()

  private struct ActiveScope {
    let url: URL
    let didStartSecurityScope: Bool
  }

  private var activeScopes: [String: ActiveScope] = [:]

  private init() {}

  /// Returns a readable root URL for the linked source, keeping its security
  /// scope active until `release(libraryId:)` or `releaseAll()`.
  func retainedRootURL(for source: LocalSource) async throws -> URL {
    guard AppConfig.current.isLocal else { throw APIError.noServer }
    if let active = activeScopes[source.libraryId] {
      return active.url
    }
    guard let bookmarkData = source.bookmarkData else {
      throw AppErrorType.missingRequiredData(
        message: "Missing folder bookmark for \(source.displayPath ?? source.libraryId).")
    }

    let resolved = try LocalFolderBookmarkService.resolveBookmark(bookmarkData)
    let didStart = resolved.url.startAccessingSecurityScopedResource()
    guard FileManager.default.isReadableFile(atPath: resolved.url.path) else {
      if didStart {
        resolved.url.stopAccessingSecurityScopedResource()
      }
      throw AppErrorType.fileNotFound(path: resolved.url.path)
    }

    activeScopes[source.libraryId] = ActiveScope(
      url: resolved.url,
      didStartSecurityScope: didStart
    )

    if resolved.isStale {
      do {
        let refreshed = try LocalFolderBookmarkService.makeBookmark(for: resolved.url)
        // Targeted UPDATE so a removed library is never re-inserted and
        // `last_scanned_at` is never overwritten.
        try await DatabaseOperator.database().updateLocalSourceBookmark(
          instanceId: source.instanceId,
          libraryId: source.libraryId,
          bookmarkData: refreshed
        )
      } catch {
        AppLogger(.offline).error(
          "Failed to refresh stale folder bookmark for \(source.libraryId): \(error.diagnosticDescription)")
      }
    }
    // Never hand back a scope that was released while we awaited.
    guard let current = activeScopes[source.libraryId], current.url == resolved.url else {
      throw AppErrorType.operationFailed(message: "Folder access was released.")
    }
    return current.url
  }

  func release(libraryId: String) {
    guard let active = activeScopes.removeValue(forKey: libraryId) else { return }
    if active.didStartSecurityScope {
      active.url.stopAccessingSecurityScopedResource()
    }
  }

  func releaseAll() {
    let scopes = activeScopes
    activeScopes.removeAll()
    for active in scopes.values where active.didStartSecurityScope {
      active.url.stopAccessingSecurityScopedResource()
    }
  }
}
