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

    let existingFiles: [LocalBookFile]
    var seriesSources: [LocalSeriesSource]
    do {
      existingFiles = try await database.fetchLocalBookFiles(
        instanceId: instanceId, libraryId: libraryId)
      seriesSources = try await database.fetchLocalSeriesSources(
        instanceId: instanceId, libraryId: libraryId)
    } catch {
      logger.error("⏭️ Linked mappings unreadable for \(libraryId): \(error.diagnosticDescription)")
      return ([], false)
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
    var hadReadFailure = scan.hasUnreadableEntries
    if scan.hasUnreadableEntries {
      logger.info("⏭️ Linked folder \(libraryId) has unreadable entries; pruning disabled")
    }

    // Refresh books whose file was actually replaced or modified in place,
    // comparing mtimes with millisecond tolerance (GRDB rounds to ms).
    for existing in existingFiles {
      guard let scanned = scannedByPath[existing.relativePath],
        existing.fileSize != scanned.fileSize
          || !LocalBookImportWorker.mtimesMatch(existing.fileMtime, scanned.fileMtime)
      else { continue }
      let fingerprint = "\(scanned.relativePath):\(scanned.fileSize):\(scanned.fileMtime?.timeIntervalSince1970 ?? 0)"
      guard !unparseableFingerprints.contains(fingerprint) else { continue }
      let (partialHash, fullHash): (String, String)
      do {
        (partialHash, fullHash) = try await LocalBookImportWorker.hashes(for: scanned.url)
      } catch {
        hadReadFailure = true
        logger.error(
          "❌ Failed to read modified linked book \(scanned.relativePath): \(error.diagnosticDescription)")
        continue
      }
      let metadata: ExtractedLocalBookMetadata
      do {
        metadata = try await LocalMetadataExtractor.extract(
          from: scanned.url, fallbackTitle: scanned.url.lastPathComponent)
      } catch {
        attemptedFingerprints.insert(fingerprint)
        unparseableFingerprints.insert(fingerprint)
        logger.warning(
          "⏭️ Skipping unparseable replacement for \(scanned.relativePath): \(error.diagnosticDescription)")
        continue
      }
      do {
        try await database.refreshLocalBookContent(
          instanceId: instanceId,
          bookId: existing.bookId,
          fileSize: scanned.fileSize,
          fileMtime: scanned.fileMtime,
          partialHash: partialHash,
          fullHash: fullHash,
          metadata: metadata
        )
        let derivedDirectory = BookStorageLayout.bookDirectoryURL(
          instanceId: instanceId, bookId: existing.bookId)
        try? FileManager.default.removeItem(at: derivedDirectory)
        await LocalCoverLoader.evictCachedDocument(path: scanned.url.path)
        await CacheManager.clearCache(forBookId: existing.bookId)
        try? await ThumbnailCache.refreshThumbnail(id: existing.bookId, type: .book)
        changedBookIds.append(existing.bookId)
        logger.info("🔄 Refreshed modified linked book in place: \(scanned.relativePath)")
      } catch {
        hadReadFailure = true
        logger.error(
          "❌ Failed to refresh modified linked book \(scanned.relativePath): \(error.diagnosticDescription)")
      }
    }

    for scanned in unmappedScanned {
      let fingerprint = "\(scanned.relativePath):\(scanned.fileSize):\(scanned.fileMtime?.timeIntervalSince1970 ?? 0)"
      guard !attemptedFingerprints.contains(fingerprint),
        !unparseableFingerprints.contains(fingerprint)
      else { continue }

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

      let stem = (scanned.url.lastPathComponent as NSString).deletingPathExtension
      let filenameNumber = LocalFolderScanner.numberSort(from: scanned.url.lastPathComponent)

      do {
        if let index = missingMappings.firstIndex(where: { $0.fullHash == fullHash }) {
          let mapping = missingMappings[index]
          var resolvedSeries: String?
          var renameMetadata: ExtractedLocalBookMetadata?
          var keepsMetadataSeriesNumber = false
          if let folder = scanned.seriesFolder {
            // Resolve the series *before* removing the mapping so single-book
            // folder renames still match their former member paths.
            resolvedSeries = try await ensureSeries(
              for: folder,
              libraryId: libraryId,
              seriesSources: &seriesSources,
              scan: scan,
              missingMappings: missingMappings,
              database: database
            )
          } else {
            // Root-level rename: keep an existing metadata series grouping,
            // or regroup from the renamed file's EPUB series metadata.
            // Moving out of a subfolder without EPUB series metadata becomes
            // a root oneshot rather than staying in the old folder series.
            if let existingSeriesId = await database.fetchBookSeriesId(
              instanceId: instanceId, bookId: mapping.bookId),
              await database.fetchLocalSeriesSource(
                instanceId: instanceId, seriesId: existingSeriesId)?.relativePath.hasPrefix("/series/") == true
            {
              resolvedSeries = existingSeriesId
              keepsMetadataSeriesNumber = true
            } else {
              renameMetadata = try? await LocalMetadataExtractor.extract(
                from: scanned.url, fallbackTitle: stem)
            }
          }
          missingMappings.remove(at: index)
          let metadataSeriesTitle = renameMetadata?.seriesGroupingTitle
          let targetSeriesId =
            resolvedSeries
            ?? (scanned.seriesFolder != nil || metadataSeriesTitle == nil ? mapping.bookId : nil)
          // Keep an existing metadata series' volume number on root renames
          // rather than overwriting it with digits from the new filename.
          let targetNumber: Double?
          if keepsMetadataSeriesNumber {
            targetNumber = nil
          } else if metadataSeriesTitle != nil {
            targetNumber = renameMetadata?.numberSort ?? filenameNumber
          } else {
            targetNumber = filenameNumber
          }
          try await database.updateLocalBookLocation(
            instanceId: instanceId,
            bookId: mapping.bookId,
            newRelativePath: scanned.relativePath,
            newSeriesId: targetSeriesId,
            newSeriesName: scanned.seriesFolder,
            metadataSeriesTitle: metadataSeriesTitle,
            number: targetNumber,
            fileMtime: scanned.fileMtime
          )
          attemptedFingerprints.insert(fingerprint)
          changedBookIds.append(mapping.bookId)
          logger.info("♻️ Re-linked moved linked book \(mapping.bookId) → \(scanned.relativePath)")
          continue
        }

        // Extract metadata before creating any series mapping so folders with
        // only unparseable files don't leave orphan `local_series_sources`.
        let metadata: ExtractedLocalBookMetadata
        do {
          metadata = try await LocalMetadataExtractor.extract(
            from: scanned.url, fallbackTitle: stem)
        } catch {
          attemptedFingerprints.insert(fingerprint)
          unparseableFingerprints.insert(fingerprint)
          logger.warning(
            "⏭️ Skipping unreadable linked book \(scanned.relativePath): \(error.diagnosticDescription)")
          continue
        }
        let resolvedSeries: String?
        if let folder = scanned.seriesFolder {
          resolvedSeries = try await ensureSeries(
            for: folder,
            libraryId: libraryId,
            seriesSources: &seriesSources,
            scan: scan,
            missingMappings: missingMappings,
            database: database
          )
        } else {
          resolvedSeries = nil
        }
        let book = try await LocalCatalogWriter.upsertBook(
          bookId: UUID().uuidString,
          libraryId: libraryId,
          seriesId: resolvedSeries,
          seriesName: scanned.seriesFolder,
          number: filenameNumber,
          fileName: scanned.url.lastPathComponent,
          fileSize: scanned.fileSize,
          fileMtime: scanned.fileMtime,
          relativePath: scanned.relativePath,
          partialHash: partialHash,
          fullHash: fullHash,
          metadata: metadata,
          metadataSeriesTitle: scanned.seriesFolder == nil ? metadata.seriesGroupingTitle : nil
        )
        attemptedFingerprints.insert(fingerprint)
        changedBookIds.append(book.id)
        logger.info("📚 Indexed linked book: \(scanned.relativePath)")
      } catch {
        // Any failure (including a failed move) must block pruning so an
        // existing book is never deleted from a half-applied move.
        hadReadFailure = true
        logger.error(
          "❌ Failed to index linked book \(scanned.relativePath): \(error.diagnosticDescription)")
      }
    }

    if hadReadFailure {
      logger.warning(
        "⏭️ Skipping linked prune pass for \(libraryId) because some files could not be read")
    } else {
      let fileManager = FileManager.default
      for mapping in missingMappings {
        let originalURL = rootURL.appendingPathComponent(
          String(mapping.relativePath.dropFirst("\(libraryId)/".count)))
        guard !LocalFolderScanner.originalOrPlaceholderExists(at: originalURL) else { continue }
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

    // Targeted UPDATE so a concurrently refreshed bookmark is never reverted
    // and a removed library row is never re-inserted.
    try? await database.updateLocalSourceLastScannedAt(
      instanceId: instanceId, libraryId: libraryId, date: Date())
    return (changedBookIds, true)
  }

  /// Resolves (or creates) the `LocalSeriesSource` mapping for a first-level
  /// subfolder, detecting subfolder renames when all member files still exist
  /// under the new folder name.
  private func ensureSeries(
    for folder: String?,
    libraryId: String,
    seriesSources: inout [LocalSeriesSource],
    scan: LocalFolderScanner.FolderScanResult,
    missingMappings: [LocalBookFile],
    database: DatabaseOperator
  ) async throws -> String? {
    guard let folder else { return nil }
    if let existing = seriesSources.first(where: { $0.relativePath == folder }) {
      return existing.seriesId
    }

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
