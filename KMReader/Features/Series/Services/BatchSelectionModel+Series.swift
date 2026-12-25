//
// BatchSelectionModel+Series.swift
//
//

import Foundation

extension BatchSelectionModel {
  func markSeries(read: Bool) async {
    let ids = selectedIdsInDisplayOrder
    guard !ids.isEmpty, !controller.isRunning else { return }

    let outcome = await SeriesBatchActions.mark(
      ids: ids,
      read: read,
      using: controller
    )
    finish(Set(outcome.failed))
  }

  func deleteSeriesFiles(instanceId: String) async {
    let ids = selectedIdsInDisplayOrder
    guard !ids.isEmpty, !controller.isRunning else { return }

    let outcome = await SeriesBatchActions.deleteFiles(
      ids: ids,
      instanceId: instanceId,
      using: controller
    )
    finish(Set(outcome.failed))
  }

  func downloadSeries(instanceId: String, unreadLimit: Int? = nil) async {
    guard !selectedIds.isEmpty, !controller.isRunning else { return }
    let outcome = await SeriesBatchActions.queueDownloads(
      ids: selectedIdsInDisplayOrder,
      instanceId: instanceId,
      unreadLimit: unreadLimit,
      using: controller
    )
    finish(Set(outcome.failed))
  }

  func updateSeriesOfflinePolicy(instanceId: String, policy: OfflinePolicy, limit: Int? = nil) async {
    guard !selectedIds.isEmpty, !controller.isRunning else { return }
    let outcome = await SeriesBatchActions.updateOfflinePolicy(
      ids: selectedIdsInDisplayOrder,
      instanceId: instanceId,
      policy: policy,
      limit: limit,
      using: controller
    )
    finish(Set(outcome.failed))
  }

  func removeSeriesDownloads(instanceId: String, readOnly: Bool) async {
    let ids = selectedIdsInDisplayOrder
    guard !ids.isEmpty, !controller.isRunning else { return }
    guard let database = try? await DatabaseOperator.database() else { return }
    var bookIds: [String] = []
    for seriesId in ids {
      bookIds.append(
        contentsOf: await database.fetchSeriesDownloadedBookIds(
          seriesId: seriesId, instanceId: instanceId, readOnly: readOnly))
    }
    guard !bookIds.isEmpty else {
      ErrorManager.shared.notify(message: String(localized: "No matching downloads found."))
      return
    }
    await OfflineManager.shared.deleteBooksWithUndo(
      seriesIds: Set(ids), instanceId: instanceId, bookIds: bookIds,
      message: String(localized: "notification.series.offlineRemoved")
    )
    finish([])
  }

  func cancelSeriesDownloads(instanceId: String) async {
    let ids = selectedIdsInDisplayOrder
    guard !ids.isEmpty, !controller.isRunning else { return }
    guard let database = try? await DatabaseOperator.database() else { return }
    var bookIds: [String] = []
    for seriesId in ids {
      bookIds.append(
        contentsOf: await database.fetchSeriesDownloadTaskBookIds(
          seriesId: seriesId, instanceId: instanceId))
    }
    guard !bookIds.isEmpty else {
      ErrorManager.shared.notify(message: String(localized: "No matching downloads found."))
      return
    }
    await OfflineManager.shared.cancelDownloadsWithUndo(
      seriesIds: Set(ids), instanceId: instanceId, bookIds: bookIds,
      message: String(localized: "notification.book.downloadCancelled", defaultValue: "Download cancelled")
    )
    finish([])
  }

  func matchSeriesWithKomf() async {
    let ids = selectedIdsInDisplayOrder
    guard !ids.isEmpty, !controller.isRunning else { return }

    let outcome = await SeriesBatchActions.matchWithKomf(
      ids: ids,
      using: controller
    )
    finish(Set(outcome.failed))
  }

  func addSeriesToCollection(collectionId: String) {
    let seriesIds = selectedIdsInDisplayOrder
    guard !seriesIds.isEmpty else { return }

    Task {
      do {
        try await CollectionService.addSeriesToCollection(
          collectionId: collectionId,
          seriesIds: seriesIds
        )
        ErrorManager.shared.notify(
          message: String(localized: "notification.series.addedToCollection"))
        await ContentProjectionNotifier.postCollectionDidChange(collectionId: collectionId)
        exit()
      } catch {
        ErrorManager.shared.alert(error: error)
      }
    }
  }

  func removeSeriesFromCollection(collectionId: String) async {
    let ids = selectedIdsInDisplayOrder
    guard !ids.isEmpty, memberCount > 0, ids.count < memberCount, !isDeletingMembers else { return }

    isDeletingMembers = true
    defer { isDeletingMembers = false }

    do {
      try await CollectionService.removeSeriesFromCollection(
        collectionId: collectionId,
        seriesIds: ids
      )
      if !AppConfig.current.isLocal {
        _ = try? await SyncService.syncCollection(id: collectionId)
      }
      ErrorManager.shared.notify(
        message: String(localized: "notification.series.removedFromCollection"))
      finishRemoval(removedIds: Set(ids))
    } catch {
      ErrorManager.shared.alert(error: error)
    }
  }
}
