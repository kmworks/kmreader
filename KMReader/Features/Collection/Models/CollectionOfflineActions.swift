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
      _ = try? await SyncService.syncCollection(id: collectionId)
      guard let database = try? await DatabaseOperator.database() else { return }
      let seriesIds =
        (try? await database.fetchCollectionDisplayItem(
          collectionId: collectionId, instanceId: instanceId))?.seriesIds ?? []
      await withTaskGroup(of: Void.self) { group in
        for seriesId in seriesIds {
          group.addTask {
            try? await SyncService.syncAllSeriesBooks(seriesId: seriesId)
          }
        }
      }
      await database.downloadCollectionOffline(
        collectionId: collectionId, instanceId: instanceId, mode: mode
      )
      ErrorManager.shared.notify(
        message: String(localized: "notification.collection.offlineDownloadQueued")
      )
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
