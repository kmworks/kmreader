//
// BatchSelectionModel+Series.swift
//
//

import Foundation

extension BatchSelectionModel {
  func markSeries(read: Bool) async {
    guard !selectedIds.isEmpty, !controller.isRunning else { return }

    let outcome = await SeriesBatchActions.mark(
      ids: Array(selectedIds),
      read: read,
      using: controller
    )
    finish(Set(outcome.failed))
  }

  func deleteSeriesFiles(instanceId: String) async {
    guard !selectedIds.isEmpty, !controller.isRunning else { return }

    let outcome = await SeriesBatchActions.deleteFiles(
      ids: Array(selectedIds),
      instanceId: instanceId,
      using: controller
    )
    finish(Set(outcome.failed))
  }

  func matchSeriesWithKomf() async {
    guard !selectedIds.isEmpty, !controller.isRunning else { return }

    let outcome = await SeriesBatchActions.matchWithKomf(
      ids: Array(selectedIds),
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
    guard !selectedIds.isEmpty, !isDeletingMembers else { return }

    isDeletingMembers = true
    defer { isDeletingMembers = false }

    do {
      try await CollectionService.removeSeriesFromCollection(
        collectionId: collectionId,
        seriesIds: Array(selectedIds)
      )
      if !AppConfig.current.isLocal {
        _ = try? await SyncService.syncCollection(id: collectionId)
      }
      ErrorManager.shared.notify(
        message: String(localized: "notification.series.removedFromCollection"))
      finish([])
    } catch {
      ErrorManager.shared.alert(error: error)
    }
  }
}
