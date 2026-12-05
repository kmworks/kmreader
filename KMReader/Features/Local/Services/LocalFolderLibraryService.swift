//
// LocalFolderLibraryService.swift
//
//

import Foundation

/// Manages user-linked folder libraries in the server-less local instance.
/// Linked originals are never copied, modified, or deleted.
@MainActor
enum LocalFolderLibraryService {
  @discardableResult
  static func addFolder(from url: URL) async throws -> KomgaLibrary {
    let accessing = url.startAccessingSecurityScopedResource()
    defer {
      if accessing {
        url.stopAccessingSecurityScopedResource()
      }
    }

    var isDirectory: ObjCBool = false
    guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory),
      isDirectory.boolValue
    else {
      throw AppErrorType.operationFailed(message: "Selected item is not a folder.")
    }

    _ = try await LocalInstanceService.ensureLocalInstance()
    let database = try await DatabaseOperator.database()
    let instanceId = LocalInstance.instanceId
    let libraryId = UUID().uuidString
    let name = url.lastPathComponent.isEmpty ? url.deletingLastPathComponent().lastPathComponent : url.lastPathComponent
    let bookmark = try LocalFolderBookmarkService.makeBookmark(for: url)

    let library = KomgaLibrary(
      instanceId: instanceId,
      libraryId: libraryId,
      name: name,
      fileSize: 0,
      booksCount: 0,
      seriesCount: 0,
      sidecarsCount: 0
    )
    let source = LocalSource(
      instanceId: instanceId,
      libraryId: libraryId,
      kind: .folder,
      bookmarkData: bookmark,
      displayPath: url.path
    )

    try await database.saveLocalFolderLibrary(library: library, source: source)
    await LocalLibraryReconciler.shared.reconcileIfNeeded(force: true)
    await postLibraryListChanged(bookIds: [])
    ErrorManager.shared.notify(message: String(localized: "Folder library added."))
    return library
  }

  static func rescan(libraryId: String) async {
    await LocalLibraryReconciler.shared.reconcileIfNeeded(force: true)
    await postLibraryListChanged(bookIds: [])
  }

  /// Removes a linked library from KMReader without touching its folder.
  static func removeLibrary(libraryId: String) async throws {
    guard libraryId != LocalInstance.defaultLibraryId else { return }
    let database = try await DatabaseOperator.database()
    let instanceId = LocalInstance.instanceId

    let storedSource = try await database.fetchLocalSources(instanceId: instanceId)
      .first(where: { $0.libraryId == libraryId })
    let rootURL = storedSource?.bookmarkData.flatMap {
      try? LocalFolderBookmarkService.resolveBookmark($0).url
    }

    let removedFiles = try await database.deleteLocalLibrary(
      instanceId: instanceId, libraryId: libraryId)
    await LocalFolderAccessManager.shared.release(libraryId: libraryId)

    let fileManager = FileManager.default
    for file in removedFiles {
      let derivedDirectory = BookStorageLayout.bookDirectoryURL(
        instanceId: instanceId, bookId: file.bookId)
      try? fileManager.removeItem(at: derivedDirectory)
      if let rootURL {
        let prefix = "\(libraryId)/"
        let pathInFolder =
          file.relativePath.hasPrefix(prefix)
          ? String(file.relativePath.dropFirst(prefix.count))
          : file.relativePath
        await LocalCoverLoader.evictCachedDocument(
          path: rootURL.appendingPathComponent(pathInFolder).path)
      }
      await CacheManager.clearCache(forBookId: file.bookId)
    }

    await postLibraryListChanged(bookIds: removedFiles.map(\.bookId))
    ErrorManager.shared.notify(message: String(localized: "Library removed from KMReader."))
  }

  private static func postLibraryListChanged(bookIds: [String]) async {
    let instanceId = LocalInstance.instanceId
    if !bookIds.isEmpty {
      await ContentProjectionNotifier.postBooksAndSeriesDidChange(
        bookIds: bookIds,
        instanceId: instanceId,
        reason: .content
      )
    }
    await SyncService.postSidebarProjectionDidChange(instanceId: instanceId)
    await DashboardSectionRefreshNotifier.postAll(
      source: .manual, reason: "Local folder libraries changed")
  }
}
