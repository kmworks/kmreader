//
// LocalLibraryReconciler+LinkedFolders.swift
//
//

import Foundation

extension LocalLibraryReconciler {
  @discardableResult
  func reconcileLinkedLibraries(
    database: DatabaseOperator,
    onlyLibraryId: String? = nil
  ) async -> Bool {
    let instanceId = LocalInstance.instanceId
    let sources: [LocalSource]
    do {
      sources = try await database.fetchLocalSources(instanceId: instanceId)
    } catch {
      logger.error("⏭️ Skipping linked reconcile; sources unreadable: \(error.diagnosticDescription)")
      return false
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

    await postLibraryChanges(
      bookIds: allChangedBookIds, source: .auto, reason: "Linked libraries reconciled")
    return allCompleted && matchedRequestedLibrary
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
      scan = try await LocalFolderScanner.scan(rootURL: rootURL, libraryId: libraryId)
    } catch {
      // The folder may have moved on disk (macOS bookmarks track file IDs);
      // release the cached scope and re-resolve once before giving up.
      await LocalFolderAccessManager.shared.release(libraryId: libraryId)
      do {
        rootURL = try await LocalFolderAccessManager.shared.retainedRootURL(for: source)
        scan = try await LocalFolderScanner.scan(rootURL: rootURL, libraryId: libraryId)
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
    do {
      seriesSources = try await database.fetchLocalSeriesSources(
        instanceId: instanceId, libraryId: libraryId)
    } catch {
      logger.error("⏭️ Linked series mappings unreadable for \(libraryId): \(error.diagnosticDescription)")
      return ([], false)
    }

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
      database: database
    )

    // Targeted UPDATE so a concurrently refreshed bookmark is never reverted
    // and a removed library row is never re-inserted.
    try? await database.updateLocalSourceLastScannedAt(
      instanceId: instanceId, libraryId: libraryId, date: Date())
    return result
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
    let missingFolderNames = Set(
      trulyMissing.compactMap { mapping -> String? in
        let parts = LocalBookLocation.pathInFolder(
          relativePath: mapping.relativePath, libraryId: libraryId
        ).split(separator: "/")
        return parts.count >= 2 ? String(parts[0]) : nil
      }
    )
    for missingFolder in missingFolderNames {
      let folderPrefix = "\(missingFolder)/"
      let formerSuffixes =
        trulyMissing
        .map {
          LocalBookLocation.pathInFolder(
            relativePath: $0.relativePath, libraryId: libraryId)
        }
        .filter { $0.hasPrefix(folderPrefix) }
        .map { String($0.dropFirst(folderPrefix.count)) }
      guard !formerSuffixes.isEmpty else { continue }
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
