//
// OfflineManager+Cleanup.swift
//

import Combine
import Foundation
import OSLog
import UniformTypeIdentifiers

#if os(iOS)
  import UIKit
#endif

/// Orphaned offline directory cleanup.
extension OfflineManager {
  /// Cleanup orphaned offline files that no longer have corresponding local database entries,
  /// and reset downloaded books whose files are gone.
  /// Returns the number of orphaned directories deleted and total bytes freed.
  func cleanupOrphanedFiles() async throws -> (deletedCount: Int, bytesFreed: Int64) {
    let fm = FileManager.default
    let baseDir = BookStorageLayout.baseDirectory()
    guard let instanceDirNames = try? fm.contentsOfDirectory(atPath: baseDir.path) else {
      return (0, 0)
    }

    // Downloads are excluded from backups while the database is not, so a restored
    // device has downloaded books without any directory.
    // `offlineDirectory` maps an empty instance id to "default".
    let instanceDirNamesWithDownloads = try await DatabaseOperator.database()
      .fetchInstanceIdsWithDownloadedBooks()
      .map { $0.isEmpty ? "default" : $0 }

    let currentInstanceId = AppConfig.current.instanceId
    var totalDeletedCount = 0
    var totalBytesFreed: Int64 = 0

    for instanceDirName in Set(instanceDirNames).union(instanceDirNamesWithDownloads) {
      let instanceDir = baseDir.appendingPathComponent(instanceDirName)
      var isDir: ObjCBool = false
      if fm.fileExists(atPath: instanceDir.path, isDirectory: &isDir), !isDir.boolValue {
        continue
      }

      let instanceId = instanceDirName == "default" ? "" : instanceDirName
      // Local library directories hold rebuildable derivatives owned by local
      // book records, not server download intents.
      if instanceId == LocalInstance.instanceId { continue }
      let result = try await cleanupOrphanedBookDirectories(
        instanceId: instanceId,
        instanceDir: instanceDir,
        skipInFlight: instanceId == currentInstanceId
      )
      totalDeletedCount += result.deletedCount
      totalBytesFreed += result.bytesFreed

      if BookStorageLayout.isDirectoryEmpty(at: instanceDir) {
        try? fm.removeItem(at: instanceDir)
      }
    }

    if totalDeletedCount > 0 {
      logger.info(
        "✅ Cleanup complete: \(totalDeletedCount) orphaned directories, \(totalBytesFreed) bytes freed")
    }

    return (totalDeletedCount, totalBytesFreed)
  }

  func cleanupOrphanedBookDirectories(
    instanceId: String,
    instanceDir: URL,
    skipInFlight: Bool
  ) async throws -> (deletedCount: Int, bytesFreed: Int64) {
    let fm = FileManager.default
    let contents: [String]
    do {
      contents = try fm.contentsOfDirectory(atPath: instanceDir.path)
    } catch CocoaError.fileReadNoSuchFile {
      contents = []
    } catch {
      return (0, 0)
    }

    // Books with an active download state; anything else on disk is orphaned.
    let statusesByBookId = try await DatabaseOperator.database()
      .fetchDownloadStatusesByBookId(instanceId: instanceId)

    var inFlightBookIds = Set<String>()
    if skipInFlight {
      inFlightBookIds.formUnion(activeTasks.keys)
      #if os(iOS)
        inFlightBookIds.formUnion(backgroundDownloadInfo.keys)
      #endif
    }

    var deletedCount = 0
    var bytesFreed: Int64 = 0
    // Checked again on disk: a download may have finished after the listing.
    var contentlessDownloadedBookIds = Set(statusesByBookId.filter { $0.value == "downloaded" }.keys)
      .subtracting(contents)
      .subtracting(inFlightBookIds)
      .filter { !fm.fileExists(atPath: instanceDir.appendingPathComponent($0).path) }
    var uninspectableCount = 0
    var firstInspectionError: Error?

    for bookId in contents {
      let bookDir = instanceDir.appendingPathComponent(bookId)

      // Skip if not a directory
      var isDir: ObjCBool = false
      guard fm.fileExists(atPath: bookDir.path, isDirectory: &isDir), isDir.boolValue else {
        continue
      }

      if inFlightBookIds.contains(bookId) {
        continue
      }

      // A directory that cannot be read is left alone: only a confirmed absence of
      // files may count as lost content.
      let hasFiles: Bool
      do {
        hasFiles = try BookStorageLayout.directoryContainsFiles(bookDir)
      } catch {
        uninspectableCount += 1
        if firstInspectionError == nil {
          firstInspectionError = error
        }
        continue
      }

      switch statusesByBookId[bookId] {
      case "downloaded":
        // A downloaded book whose directory holds no files lost its content (purged
        // cache or interrupted finalize): drop the shell and reset its status below
        // so it no longer reads as downloaded.
        guard !hasFiles else { continue }
        contentlessDownloadedBookIds.insert(bookId)
      case .some:
        // Pending/failed downloads keep partial content for resume on retry.
        guard !hasFiles else { continue }
      case .none:
        break
      }

      if let size = try? BookStorageLayout.calculateDirectorySize(bookDir) {
        bytesFreed += size
      }

      do {
        try fm.removeItem(at: bookDir)
        deletedCount += 1
        logger.info("🗑️ Cleaned up orphaned offline directory: \(bookId)")
      } catch {
        logger.error("❌ Failed to cleanup orphaned directory \(bookId): \(error)")
      }
    }

    if let firstInspectionError {
      logger.error(
        "❌ Skipped \(uninspectableCount) offline directories that could not be inspected: \(firstInspectionError)"
      )
    }

    if !contentlessDownloadedBookIds.isEmpty {
      let bookIds = Array(contentlessDownloadedBookIds)
      let readListIds = try await DatabaseOperator.database().resetLostDownloads(
        bookIds: bookIds, instanceId: instanceId)
      logger.info("♻️ Reset \(bookIds.count) downloaded books whose files are gone")
      await postDownloadProjectionsDidChange(bookIds: bookIds, instanceId: instanceId)
      await ContentProjectionNotifier.postReadListsDidChange(readListIds: readListIds)
      if instanceId == AppConfig.current.instanceId {
        await refreshQueueStatus(instanceId: instanceId)
      }
    }

    return (deletedCount, bytesFreed)
  }
}
