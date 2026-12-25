//
// BatchSelectionModel+Books.swift
//
//

import Foundation

extension BatchSelectionModel {
  func markBooks(read: Bool, instanceId: String, seriesId: String? = nil) async {
    let ids = selectedIdsInDisplayOrder
    guard !ids.isEmpty, !controller.isRunning else { return }

    let outcome = await BookBatchActions.mark(
      ids: ids,
      read: read,
      instanceId: instanceId,
      seriesId: seriesId,
      using: controller
    )
    finish(Set(outcome.failed))
  }

  func deleteBookFiles(instanceId: String) async {
    let ids = selectedIdsInDisplayOrder
    guard !ids.isEmpty, !controller.isRunning else { return }

    let outcome = await BookBatchActions.deleteFiles(
      ids: ids,
      instanceId: instanceId,
      using: controller
    )
    finish(Set(outcome.failed))
  }

  func downloadBooks(instanceId: String) async {
    guard !selectedIds.isEmpty, !controller.isRunning else { return }
    let outcome = await BookBatchActions.queueDownloads(
      ids: selectedIdsInDisplayOrder,
      instanceId: instanceId
    )
    finish(Set(outcome.failed))
  }

  func removeBooksDownloads(instanceId: String) async {
    let ids = selectedIdsInDisplayOrder
    guard !ids.isEmpty, !controller.isRunning else { return }
    guard let database = try? await DatabaseOperator.database() else { return }
    let downloadedIds = try? await database.filterBookIds(ids, matching: .downloaded, instanceId: instanceId)
    guard let bookIds = downloadedIds, !bookIds.isEmpty else {
      ErrorManager.shared.notify(message: String(localized: "No matching downloads found."))
      return
    }
    var seriesIds = Set<String>()
    for bookId in bookIds {
      if let item = try? await database.fetchBookDisplayItem(bookId: bookId, instanceId: instanceId) {
        seriesIds.insert(item.book.seriesId)
      }
    }
    await OfflineManager.shared.deleteBooksWithUndo(
      seriesIds: seriesIds, instanceId: instanceId, bookIds: bookIds,
      message: String(localized: "notification.book.offlineRemoved")
    )
    finish([])
  }

  func cancelBooksDownloads(instanceId: String) async {
    let ids = selectedIdsInDisplayOrder
    guard !ids.isEmpty, !controller.isRunning else { return }
    guard let database = try? await DatabaseOperator.database() else { return }
    let taskIds = (try? await database.filterBookIds(ids, matching: .notDownloaded, instanceId: instanceId)) ?? []
    guard !taskIds.isEmpty else {
      ErrorManager.shared.notify(message: String(localized: "No matching downloads found."))
      return
    }
    var seriesIds = Set<String>()
    for bookId in taskIds {
      if let item = try? await database.fetchBookDisplayItem(bookId: bookId, instanceId: instanceId) {
        seriesIds.insert(item.book.seriesId)
      }
    }
    await OfflineManager.shared.cancelDownloadsWithUndo(
      seriesIds: seriesIds, instanceId: instanceId, bookIds: taskIds,
      message: String(localized: "notification.book.downloadCancelled", defaultValue: "Download cancelled")
    )
    finish([])
  }

  func addBooksToReadList(readListId: String) {
    let bookIds = selectedIdsInDisplayOrder
    guard !bookIds.isEmpty else { return }

    Task {
      do {
        try await ReadListService.addBooksToReadList(
          readListId: readListId,
          bookIds: bookIds
        )
        ErrorManager.shared.notify(
          message: String(localized: "notification.book.booksAddedToReadList"))
        await ContentProjectionNotifier.postReadListDidChange(readListId: readListId)
        exit()
      } catch {
        ErrorManager.shared.alert(error: error)
      }
    }
  }

  func removeBooksFromReadList(readListId: String) async {
    let ids = selectedIdsInDisplayOrder
    guard !ids.isEmpty, memberCount > 0, ids.count < memberCount, !isDeletingMembers else { return }

    isDeletingMembers = true
    defer { isDeletingMembers = false }

    do {
      try await ReadListService.removeBooksFromReadList(
        readListId: readListId,
        bookIds: ids
      )
      ErrorManager.shared.notify(
        message: String(localized: "notification.readList.booksRemoved"))
      finishRemoval(removedIds: Set(ids))
    } catch {
      ErrorManager.shared.alert(error: error)
    }
  }
}
