//
// BatchSelectionModel+Books.swift
//
//

import Foundation

extension BatchSelectionModel {
  func markBooks(read: Bool, instanceId: String, seriesId: String? = nil) async {
    guard !selectedIds.isEmpty, !controller.isRunning else { return }

    let outcome = await BookBatchActions.mark(
      ids: Array(selectedIds),
      read: read,
      instanceId: instanceId,
      seriesId: seriesId,
      using: controller
    )
    finish(Set(outcome.failed))
  }

  func deleteBookFiles(instanceId: String) async {
    guard !selectedIds.isEmpty, !controller.isRunning else { return }

    let outcome = await BookBatchActions.deleteFiles(
      ids: Array(selectedIds),
      instanceId: instanceId,
      using: controller
    )
    finish(Set(outcome.failed))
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
    guard !selectedIds.isEmpty, !isDeletingMembers else { return }

    isDeletingMembers = true
    defer { isDeletingMembers = false }

    do {
      try await ReadListService.removeBooksFromReadList(
        readListId: readListId,
        bookIds: Array(selectedIds)
      )
      ErrorManager.shared.notify(
        message: String(localized: "notification.readList.booksRemoved"))
      finish([])
    } catch {
      ErrorManager.shared.alert(error: error)
    }
  }
}
