//
// LocalLibraryReconciler+LinkedFolders.swift
//
//

import Foundation

extension LocalLibraryReconciler {
  func reconcileLinkedLibraries(
    database: DatabaseOperator,
    onlyLibraryId: String? = nil
  ) async -> (completed: Bool, changedBookIds: [String]) {
    let instanceId = LocalInstance.instanceId
    let sources: [LocalSource]
    do {
      sources = try await database.fetchLocalSources(instanceId: instanceId)
    } catch {
      logger.error("⏭️ Skipping linked reconcile; sources unreadable: \(error.diagnosticDescription)")
      return (false, [])
    }

    var allChangedBookIds: [String] = []
    var allCompleted = true
    var matchedRequestedLibrary = onlyLibraryId == nil
    for source in sources where source.kind == .folder {
      if let onlyLibraryId, source.libraryId != onlyLibraryId { continue }
      matchedRequestedLibrary = true
      let result = await reconcileLinkedFolder(source, database: database)
      allChangedBookIds.append(contentsOf: result.changed)
      allCompleted = allCompleted && result.completed
    }

    return (allCompleted && matchedRequestedLibrary, allChangedBookIds)
  }

  /// Reconciles one linked folder. If the folder is disconnected, evicted to
  /// iCloud, or any part of it cannot be read, no rows are pruned.
  private func reconcileLinkedFolder(
    _ source: LocalSource,
    database: DatabaseOperator
  ) async -> (changed: [String], completed: Bool) {
    let instanceId = LocalInstance.instanceId
    let libraryId = source.libraryId

    var rootURL: URL
    do {
      rootURL = try await LocalFolderAccessManager.shared.retainedRootURL(for: source)
    } catch {
      logger.warning(
        "⏭️ Linked folder unavailable, skipping reconcile: \(source.displayPath ?? libraryId)")
      return ([], false)
    }

    var scan: LocalFolderScanner.FolderScanResult
    do {
      scan = try await LocalFolderScanner.scan(
        rootURL: rootURL, libraryId: libraryId, oneshotsDirectory: source.oneshotsDirectory)
    } catch {
      // The folder may have moved on disk (macOS bookmarks track file IDs);
      // release the cached scope and re-resolve once before giving up.
      await LocalFolderAccessManager.shared.release(libraryId: libraryId)
      do {
        rootURL = try await LocalFolderAccessManager.shared.retainedRootURL(for: source)
        scan = try await LocalFolderScanner.scan(
          rootURL: rootURL, libraryId: libraryId, oneshotsDirectory: source.oneshotsDirectory)
      } catch {
        logger.warning(
          "⏭️ Linked folder scan failed, skipping prune for \(libraryId): \(error.diagnosticDescription)")
        return ([], false)
      }
    }

    if scan.hasUnreadableEntries {
      logger.info("⏭️ Linked folder \(libraryId) has unreadable entries; pruning disabled")
    }

    var seriesSources: [LocalSeriesSource] = []
    var bookSeriesIds: [String: String] = [:]
    do {
      seriesSources = try await database.fetchLocalSeriesSources(
        instanceId: instanceId, libraryId: libraryId)
      bookSeriesIds = try await database.fetchLocalBookSeriesIds(
        instanceId: instanceId, libraryId: libraryId)
    } catch {
      logger.error("⏭️ Linked series mappings unreadable for \(libraryId): \(error.diagnosticDescription)")
      return ([], false)
    }
    let seriesIdByFolder = Dictionary(
      seriesSources.filter { !$0.relativePath.hasPrefix("/series/") }.map {
        ($0.relativePath, $0.seriesId)
      },
      uniquingKeysWith: { first, _ in first }
    )
    let seriesPathById = Dictionary(
      seriesSources.map { ($0.seriesId, $0.relativePath) },
      uniquingKeysWith: { first, _ in first }
    )

    let scanned = scan.files.map {
      ScannedLocalFile(
        url: $0.url,
        relativePath: $0.relativePath,
        seriesFolder: $0.seriesFolder,
        fileSize: $0.fileSize,
        fileMtime: $0.fileMtime,
        fileInode: BookStorageLayout.fileInode(for: $0.url)
      )
    }

    let result = await reconcileLibraryFiles(
      libraryId: libraryId,
      scannedFiles: scanned,
      canPrune: !scan.hasUnreadableEntries,
      originalURL: { relativePath in
        rootURL.appendingPathComponent(
          LocalBookLocation.pathInFolder(relativePath: relativePath, libraryId: libraryId))
      },
      originalExists: { LocalFolderScanner.originalOrPlaceholderExists(at: $0) },
      resolveFolderSeries: { folder, missingMappings, scannedPaths in
        try await self.ensureSeries(
          for: folder,
          libraryId: libraryId,
          seriesSources: &seriesSources,
          scannedPaths: scannedPaths,
          missingMappings: missingMappings,
          database: database
        )
      },
      needsRegrouping: { mapping, scanned in
        Self.bookNeedsSeriesRegrouping(
          mapping: mapping,
          scanned: scanned,
          bookSeriesIds: bookSeriesIds,
          seriesIdByFolder: seriesIdByFolder,
          seriesPathById: seriesPathById
        )
      },
      database: database
    )

    // Targeted UPDATE so a concurrently refreshed bookmark is never reverted
    // and a removed library row is never re-inserted. Skip unchanged scans
    // within the hour so foreground reconciles stay read-only.
    if !result.changed.isEmpty
      || source.lastScannedAt.map({ Date().timeIntervalSince($0) >= 3600 }) ?? true
    {
      try? await database.updateLocalSourceLastScannedAt(
        instanceId: instanceId, libraryId: libraryId, date: Date())
    }
    return result
  }

  /// Whether an unchanged file sits in the wrong kind of series for its
  /// current location: folder files belong to their folder's series, while
  /// root and `oneshotsDirectory` files must be oneshots or EPUB-grouped.
  private static func bookNeedsSeriesRegrouping(
    mapping: LocalBookFile,
    scanned: ScannedLocalFile,
    bookSeriesIds: [String: String],
    seriesIdByFolder: [String: String],
    seriesPathById: [String: String]
  ) -> Bool {
    guard let currentSeriesId = bookSeriesIds[mapping.bookId] else { return false }

    if let folder = scanned.seriesFolder {
      if let folderSeriesId = seriesIdByFolder[folder] {
        return currentSeriesId != folderSeriesId
      }
      if currentSeriesId == mapping.bookId { return true }
      if let currentPath = seriesPathById[currentSeriesId] {
        return currentPath.hasPrefix("/series/")
      }
      return true
    }

    if currentSeriesId == mapping.bookId { return false }
    if let currentPath = seriesPathById[currentSeriesId],
      currentPath.hasPrefix("/series/")
    {
      return false
    }
    return true
  }

  /// Resolves (or creates) the `LocalSeriesSource` mapping for a first-level
  /// subfolder, detecting subfolder renames when all member files still exist
  /// under the new folder name.
  private func ensureSeries(
    for folder: String?,
    libraryId: String,
    seriesSources: inout [LocalSeriesSource],
    scannedPaths: Set<String>,
    missingMappings: [LocalBookFile],
    database: DatabaseOperator
  ) async throws -> String? {
    guard let folder else { return nil }
    if let existing = seriesSources.first(where: { $0.relativePath == folder }) {
      return existing.seriesId
    }

    let trulyMissing = missingMappings.filter { !scannedPaths.contains($0.relativePath) }
    var missingSuffixesByFolder: [String: [String]] = [:]
    for mapping in trulyMissing {
      let parts = LocalBookLocation.pathInFolder(
        relativePath: mapping.relativePath, libraryId: libraryId
      ).split(separator: "/")
      guard parts.count >= 2 else { continue }
      let folderName = String(parts[0])
      let suffix = parts.dropFirst().joined(separator: "/")
      missingSuffixesByFolder[folderName, default: []].append(suffix)
    }
    for (missingFolder, formerSuffixes) in missingSuffixesByFolder {
      let stillMissing = formerSuffixes.contains { suffix in
        !scannedPaths.contains("\(libraryId)/\(folder)/\(suffix)")
      }
      if !stillMissing,
        let sourceIndex = seriesSources.firstIndex(where: { $0.relativePath == missingFolder })
      {
        let mapping = seriesSources[sourceIndex]
        try await database.updateLocalSeriesSourcePath(
          instanceId: LocalInstance.instanceId,
          seriesId: mapping.seriesId,
          newRelativePath: folder,
          newName: folder
        )
        seriesSources[sourceIndex].relativePath = folder
        logger.info("♻️ Re-linked renamed series folder \(missingFolder) → \(folder)")
        return mapping.seriesId
      }
    }

    // Persist the new mapping up front so a failing first book cannot split
    // the folder across multiple series on the next pass.
    let newSeriesId = UUID().uuidString
    let mapping = LocalSeriesSource(
      instanceId: LocalInstance.instanceId,
      seriesId: newSeriesId,
      libraryId: libraryId,
      relativePath: folder
    )
    try await database.saveLocalSeriesSource(mapping)
    seriesSources.append(mapping)
    return newSeriesId
  }
}
