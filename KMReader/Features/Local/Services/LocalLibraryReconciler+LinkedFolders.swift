//
// LocalLibraryReconciler+LinkedFolders.swift
//
//

import Foundation

extension LocalLibraryReconciler {
  func reconcileLinkedLibraries(database: DatabaseOperator) async {
    let instanceId = LocalInstance.instanceId
    let sources: [LocalSource]
    do {
      sources = try await database.fetchLocalSources(instanceId: instanceId)
    } catch {
      logger.error("⏭️ Skipping linked reconcile; sources unreadable: \(error.diagnosticDescription)")
      return
    }

    var allChangedBookIds: [String] = []
    for source in sources where source.kind == .folder {
      let changed = await reconcileLinkedFolder(source, database: database)
      allChangedBookIds.append(contentsOf: changed)
    }

    if !allChangedBookIds.isEmpty {
      await ContentProjectionNotifier.postBooksAndSeriesDidChange(
        bookIds: allChangedBookIds,
        instanceId: instanceId,
        reason: .content
      )
      await SyncService.postSidebarProjectionDidChange(instanceId: instanceId)
      await DashboardSectionRefreshNotifier.postAll(
        source: .auto, reason: "Linked libraries reconciled")
    }
  }

  /// Reconciles one linked folder. If the folder is disconnected or any part
  /// of it cannot be read, no rows are pruned for that library.
  private func reconcileLinkedFolder(
    _ source: LocalSource,
    database: DatabaseOperator
  ) async -> [String] {
    let instanceId = LocalInstance.instanceId
    let libraryId = source.libraryId

    let rootURL: URL
    do {
      rootURL = try await LocalFolderAccessManager.shared.retainedRootURL(for: source)
    } catch {
      logger.warning(
        "⏭️ Linked folder unavailable, skipping reconcile: \(source.displayPath ?? libraryId)")
      return []
    }

    let scan: LocalFolderScanner.FolderScanResult
    do {
      scan = try await LocalFolderScanner.scan(rootURL: rootURL, libraryId: libraryId)
    } catch {
      logger.warning(
        "⏭️ Linked folder scan failed, skipping prune for \(libraryId): \(error.diagnosticDescription)")
      return []
    }

    let existingFiles: [LocalBookFile]
    var seriesSources: [LocalSeriesSource]
    do {
      existingFiles = try await database.fetchLocalBookFiles(
        instanceId: instanceId, libraryId: libraryId)
      seriesSources = try await database.fetchLocalSeriesSources(
        instanceId: instanceId, libraryId: libraryId)
    } catch {
      logger.error("⏭️ Linked mappings unreadable for \(libraryId): \(error.diagnosticDescription)")
      return []
    }

    let scannedPaths = Set(scan.files.map(\.relativePath))
    let mappedPaths = Set(existingFiles.map(\.relativePath))
    let scannedByPath = Dictionary(
      scan.files.map { ($0.relativePath, $0) },
      uniquingKeysWith: { first, _ in first }
    )

    var missingMappings = existingFiles.filter { !scannedPaths.contains($0.relativePath) }
    let unmappedScanned = scan.files.filter { !mappedPaths.contains($0.relativePath) }
    if !missingMappings.isEmpty {
      attemptedFingerprints.removeAll()
    }

    var changedBookIds: [String] = []
    var hadReadFailure = false

    // Refresh books whose file was replaced or modified in place.
    for existing in existingFiles {
      guard let scanned = scannedByPath[existing.relativePath],
        existing.fileSize != scanned.fileSize || existing.fileMtime != scanned.fileMtime
      else { continue }
      do {
        let (partialHash, fullHash) = try await LocalBookImportWorker.hashes(for: scanned.url)
        let metadata = try await LocalMetadataExtractor.extract(
          from: scanned.url, fallbackTitle: scanned.url.lastPathComponent)
        _ = try await LocalCatalogWriter.upsertBook(
          bookId: existing.bookId,
          libraryId: libraryId,
          seriesId: try await ensureSeries(
            for: scanned.seriesFolder,
            rootURL: rootURL,
            libraryId: libraryId,
            seriesSources: &seriesSources,
            scan: scan,
            missingMappings: missingMappings,
            database: database
          )?.seriesId,
          seriesName: scanned.seriesFolder,
          number: LocalFolderScanner.numberSort(from: scanned.url.lastPathComponent),
          fileName: scanned.url.lastPathComponent,
          fileSize: scanned.fileSize,
          fileMtime: scanned.fileMtime,
          relativePath: scanned.relativePath,
          partialHash: partialHash,
          fullHash: fullHash,
          metadata: metadata
        )
        changedBookIds.append(existing.bookId)
      } catch {
        hadReadFailure = true
        logger.error(
          "❌ Failed to refresh modified linked book \(scanned.relativePath): \(error.diagnosticDescription)")
      }
    }

    for scanned in unmappedScanned {
      let fingerprint = "\(scanned.relativePath):\(scanned.fileSize):\(scanned.fileMtime?.timeIntervalSince1970 ?? 0)"
      guard !attemptedFingerprints.contains(fingerprint) else { continue }

      let partialHash: String
      let fullHash: String
      do {
        (partialHash, fullHash) = try await LocalBookImportWorker.hashes(for: scanned.url)
      } catch {
        hadReadFailure = true
        logger.error(
          "⏭️ Could not read linked file \(scanned.relativePath): \(error.diagnosticDescription)")
        continue
      }

      do {
        let resolvedSeries = try await ensureSeries(
          for: scanned.seriesFolder,
          rootURL: rootURL,
          libraryId: libraryId,
          seriesSources: &seriesSources,
          scan: scan,
          missingMappings: missingMappings,
          database: database
        )

        if let index = missingMappings.firstIndex(where: { $0.fullHash == fullHash }) {
          let mapping = missingMappings.remove(at: index)
          try await database.updateLocalBookLocation(
            instanceId: instanceId,
            bookId: mapping.bookId,
            newRelativePath: scanned.relativePath,
            newSeriesId: resolvedSeries?.seriesId ?? mapping.bookId,
            fileMtime: scanned.fileMtime
          )
          if let seriesSource = resolvedSeries?.seriesSource {
            try await database.saveLocalSeriesSource(seriesSource)
          }
          attemptedFingerprints.insert(fingerprint)
          changedBookIds.append(mapping.bookId)
          logger.info("♻️ Re-linked moved linked book \(mapping.bookId) → \(scanned.relativePath)")
          continue
        }

        let stem = (scanned.url.lastPathComponent as NSString).deletingPathExtension
        let metadata = try await LocalMetadataExtractor.extract(
          from: scanned.url, fallbackTitle: stem)
        let book = try await LocalCatalogWriter.upsertBook(
          bookId: UUID().uuidString,
          libraryId: libraryId,
          seriesId: resolvedSeries?.seriesId,
          seriesName: scanned.seriesFolder,
          number: LocalFolderScanner.numberSort(from: scanned.url.lastPathComponent),
          fileName: scanned.url.lastPathComponent,
          fileSize: scanned.fileSize,
          fileMtime: scanned.fileMtime,
          relativePath: scanned.relativePath,
          partialHash: partialHash,
          fullHash: fullHash,
          metadata: metadata,
          seriesSource: resolvedSeries?.seriesSource
        )
        attemptedFingerprints.insert(fingerprint)
        changedBookIds.append(book.id)
        logger.info("📚 Indexed linked book: \(scanned.relativePath)")
      } catch {
        logger.error(
          "❌ Failed to index linked book \(scanned.relativePath): \(error.diagnosticDescription)")
      }
    }

    if hadReadFailure {
      logger.warning("⏭️ Skipping linked prune pass for \(libraryId) because some files could not be read")
    } else {
      let fileManager = FileManager.default
      for mapping in missingMappings {
        let originalURL = rootURL.appendingPathComponent(
          String(mapping.relativePath.dropFirst("\(libraryId)/".count)))
        guard !fileManager.fileExists(atPath: originalURL.path) else { continue }
        do {
          guard
            try await database.deleteLocalBook(
              instanceId: instanceId,
              bookId: mapping.bookId,
              expectedRelativePath: mapping.relativePath
            ) != nil
          else { continue }
          let derivedDirectory = BookStorageLayout.bookDirectoryURL(
            instanceId: instanceId, bookId: mapping.bookId)
          try? fileManager.removeItem(at: derivedDirectory)
          await LocalCoverLoader.evictCachedDocument(path: originalURL.path)
          await CacheManager.clearCache(forBookId: mapping.bookId)
          changedBookIds.append(mapping.bookId)
          logger.info("🧹 Pruned missing linked book: \(mapping.relativePath)")
        } catch {
          logger.error(
            "❌ Failed to prune linked book \(mapping.bookId): \(error.diagnosticDescription)")
        }
      }
    }

    var updatedSource = source
    updatedSource.lastScannedAt = Date()
    try? await database.updateLocalSource(updatedSource)
    return changedBookIds
  }

  /// Resolves (or creates) the `LocalSeriesSource` mapping for a first-level
  /// subfolder, detecting subfolder renames when all member hashes still match
  /// a missing series mapping.
  private func ensureSeries(
    for folder: String?,
    rootURL: URL,
    libraryId: String,
    seriesSources: inout [LocalSeriesSource],
    scan: LocalFolderScanner.FolderScanResult,
    missingMappings: [LocalBookFile],
    database: DatabaseOperator
  ) async throws -> (seriesId: String, seriesSource: LocalSeriesSource?)? {
    guard let folder else { return nil }
    if let existing = seriesSources.first(where: { $0.relativePath == folder }) {
      return (existing.seriesId, nil)
    }

    // Subfolder rename detection: a missing series mapping whose former books
    // now all live under `folder` with matching relative names.
    let prefix = "\(libraryId)/"
    let missingFolderNames = Set(
      missingMappings.compactMap { mapping -> String? in
        guard mapping.relativePath.hasPrefix(prefix) else { return nil }
        let parts = mapping.relativePath.dropFirst(prefix.count).split(separator: "/")
        return parts.count >= 2 ? String(parts[0]) : nil
      }
    )
    for missingFolder in missingFolderNames {
      let folderPrefix = "\(libraryId)/\(missingFolder)/"
      let formerPaths =
        missingMappings
        .filter { $0.relativePath.hasPrefix(folderPrefix) }
        .map(\.relativePath)
      guard !formerPaths.isEmpty else { continue }
      let stillMissing = formerPaths.contains { path in
        let suffix = String(path.dropFirst(folderPrefix.count))
        return !scan.files.contains { $0.relativePath == "\(libraryId)/\(folder)/\(suffix)" }
      }
      if !stillMissing,
        let mapping = seriesSources.first(where: { $0.relativePath == missingFolder })
      {
        try await database.updateLocalSeriesSourcePath(
          instanceId: LocalInstance.instanceId,
          seriesId: mapping.seriesId,
          newRelativePath: folder
        )
        logger.info("♻️ Re-linked renamed series folder \(missingFolder) → \(folder)")
        return (mapping.seriesId, nil)
      }
    }

    let newSeriesId = UUID().uuidString
    let mapping = LocalSeriesSource(
      instanceId: LocalInstance.instanceId,
      seriesId: newSeriesId,
      libraryId: libraryId,
      relativePath: folder
    )
    seriesSources.append(mapping)
    return (newSeriesId, mapping)
  }
}
