//
// CollectionOfflineActions.swift
//
//

import Foundation

/// Command layer for collection-wide manual downloads, shared by the detail
/// page actions section, detail menu, and collection context menus.
struct CollectionOfflineActions {
  let collectionId: String
  let instanceId: String
  var onMutationCompleted: (() -> Void)? = nil

  static let limitPresets: [Int] = [1, 3, 5, 10, 25, 50, 0]

  func perform(_ action: SeriesDownloadAction) {
    switch action {
    case .download:
      downloadAll()
    case .downloadUnread:
      downloadUnread(limit: 0)
    case .removeRead:
      remove(readOnly: true)
    case .remove:
      remove(readOnly: false)
    case .cancel:
      cancelDownload()
    }
  }

  func downloadAll() {
    download(mode: .all)
  }

  func downloadUnread(limit: Int) {
    download(mode: .unread(limit: limit))
  }

  private func download(mode: DatabaseOperator.OfflineQueueMode) {
    Task {
      let session = APIClient.shared.session
      guard session.instanceId == instanceId, session.isActive else { return }
      _ = try? await SyncService.syncCollection(id: collectionId, session: session)
      var syncError: Error?
      do {
        try await SyncService.syncAllCollectionSeries(collectionId: collectionId, session: session)
      } catch is CancellationError {
        return
      } catch {
        syncError = error
      }
      guard session.isActive, let database = try? await DatabaseOperator.database() else { return }
      let seriesIds =
        (try? await database.fetchCollectionDisplayItem(
          collectionId: collectionId, instanceId: instanceId))?.seriesIds ?? []
      // Bound concurrency so large collections don't flood the server and GRDB.
      await withTaskGroup(of: Error?.self) { group in
        var iterator = seriesIds.makeIterator()
        var active = 0
        func submitNext() {
          guard let seriesId = iterator.next() else { return }
          group.addTask {
            do {
              try await SyncService.syncAllSeriesBooks(seriesId: seriesId, session: session)
              return nil
            } catch {
              return error
            }
          }
          active += 1
        }
        for _ in 0..<4 { submitNext() }
        while active > 0 {
          if let error = await group.next() ?? nil, syncError == nil {
            syncError = error
          }
          active -= 1
          submitNext()
        }
      }
      guard session.isActive else { return }
      do {
        let queuedCount = try await database.downloadCollectionOffline(
          collectionId: collectionId, instanceId: instanceId, mode: mode
        )
        // A member whose sync failed wasn't queued; say so instead of claiming success.
        if let syncError {
          ErrorManager.shared.alert(error: syncError)
        } else {
          ErrorManager.shared.notify(
            message: queuedCount > 0
              ? String(localized: "notification.collection.offlineDownloadQueued")
              : String(localized: "No new books were added to the offline queue.")
          )
        }
      } catch {
        ErrorManager.shared.alert(error: error)
      }
      onMutationCompleted?()
    }
  }

  func remove(readOnly: Bool) {
    Task {
      guard let database = try? await DatabaseOperator.database() else { return }
      let bookIds = await database.fetchCollectionDownloadedBookIds(
        collectionId: collectionId, instanceId: instanceId, readOnly: readOnly
      )
      guard !bookIds.isEmpty else { return }
      let seriesIds = Set(
        (try? await database.fetchCollectionDisplayItem(
          collectionId: collectionId, instanceId: instanceId))?.seriesIds ?? []
      )
      await OfflineManager.shared.deleteBooksWithUndo(
        seriesIds: seriesIds, instanceId: instanceId, bookIds: bookIds,
        message: String(localized: "notification.series.offlineRemoved")
      )
      onMutationCompleted?()
    }
  }

  func cancelDownload() {
    Task {
      guard let database = try? await DatabaseOperator.database() else { return }
      let bookIds = await database.fetchCollectionDownloadTaskBookIds(
        collectionId: collectionId, instanceId: instanceId
      )
      guard !bookIds.isEmpty else { return }
      let seriesIds = Set(
        (try? await database.fetchCollectionDisplayItem(
          collectionId: collectionId, instanceId: instanceId))?.seriesIds ?? []
      )
      await OfflineManager.shared.cancelDownloadsWithUndo(
        seriesIds: seriesIds, instanceId: instanceId, bookIds: bookIds,
        message: String(localized: "notification.book.downloadCancelled", defaultValue: "Download cancelled")
      )
      onMutationCompleted?()
    }
  }
}
