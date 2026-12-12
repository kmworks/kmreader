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
      throw AppErrorType.operationFailed(
        message: String(localized: "Selected item is not a folder."))
    }

    _ = try await LocalInstanceService.ensureLocalInstance()
    let database = try await DatabaseOperator.database()
    let instanceId = LocalInstance.instanceId

    let standardizedPath = url.resolvingSymlinksInPath().standardizedFileURL.path
    let managedPath = BookStorageLayout.localLibraryDirectoryURL()
      .resolvingSymlinksInPath().standardizedFileURL.path
    func pathsOverlap(_ lhs: String, _ rhs: String) -> Bool {
      lhs == rhs || lhs.hasPrefix(rhs + "/") || rhs.hasPrefix(lhs + "/")
    }
    guard !pathsOverlap(standardizedPath, managedPath) else {
      throw AppErrorType.operationFailed(
        message: String(localized: "This folder overlaps with KMReader's managed library."))
    }

    let existingSources = try await database.fetchLocalSources(instanceId: instanceId)
    for existing in existingSources where existing.kind == .folder {
      if let bookmark = existing.bookmarkData,
        let resolved = try? LocalFolderBookmarkService.resolveBookmark(bookmark).url
      {
        let existingPath = resolved.resolvingSymlinksInPath().standardizedFileURL.path
        guard !pathsOverlap(standardizedPath, existingPath) else {
          throw AppErrorType.operationFailed(
            message: String(
              localized: "This folder is already linked or nested inside another linked folder in KMReader."))
        }
      }
    }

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

  @discardableResult
  static func rescan(libraryId: String) async -> Bool {
    let didRun = await LocalLibraryReconciler.shared.rescanLibrary(libraryId: libraryId)
    await postLibraryListChanged(bookIds: [])
    return didRun
  }

  static func updateLibrary(
    libraryId: String,
    name: String,
    oneshotsDirectory: String?,
    importComicInfoCollections: Bool,
    importComicInfoReadLists: Bool
  ) async throws {
    let trimmedName = name.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmedName.isEmpty else {
      throw AppErrorType.validationFailed(
        message: String(localized: "Library name cannot be empty."))
    }
    let trimmedOneshots = oneshotsDirectory?.trimmingCharacters(in: .whitespacesAndNewlines)
    let normalizedOneshots = (trimmedOneshots?.isEmpty ?? true) ? nil : trimmedOneshots

    let database = try await DatabaseOperator.database()
    let instanceId = LocalInstance.instanceId
    let groupingChanged = try await database.updateLocalFolderLibrary(
      instanceId: instanceId,
      libraryId: libraryId,
      name: trimmedName,
      oneshotsDirectory: normalizedOneshots,
      importComicInfoCollections: importComicInfoCollections,
      importComicInfoReadLists: importComicInfoReadLists
    )
    if groupingChanged {
      // Re-grouping hashes and re-reads every affected book; let the caller
      // finish saving immediately while the reconciler posts updates on completion.
      Task {
        await LocalLibraryReconciler.shared.rescanLibrary(libraryId: libraryId)
      }
    }
    await postLibraryListChanged(bookIds: [])
  }

  /// Removes a linked library from KMReader without touching its folder.
  static func removeLibrary(libraryId: String) async throws {
    try await LocalLibraryReconciler.shared.removeLinkedLibrary(libraryId: libraryId)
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
