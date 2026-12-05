//
// LocalBookOrganizer.swift
//
//

import Foundation

/// Local-only book actions (read status, deleting managed files and records).
@MainActor
enum LocalBookOrganizer {
  static func deleteBook(bookId: String) async throws {
    let instanceId = LocalInstance.instanceId
    let database = try await DatabaseOperator.database()
    guard let mapping = await database.fetchLocalBookFile(instanceId: instanceId, bookId: bookId) else {
      return
    }
    // Linked-folder originals are owned by the user's folder and re-indexed on
    // the next scan; they can never be deleted from KMReader.
    guard mapping.sourceLibraryId == nil || mapping.sourceLibraryId == LocalInstance.defaultLibraryId else {
      throw AppErrorType.operationFailed(
        message: String(localized: "Books in a linked folder cannot be deleted from KMReader."))
    }
    guard let file = try await database.deleteLocalBook(instanceId: instanceId, bookId: bookId) else {
      return
    }

    let originalURL = BookStorageLayout.localLibraryDirectoryURL()
      .appendingPathComponent(file.relativePath)
    try? FileManager.default.removeItem(at: originalURL)
    await LocalCoverLoader.evictCachedDocument(path: originalURL.path)
    let derivedDirectory = BookStorageLayout.bookDirectoryURL(
      instanceId: instanceId, bookId: bookId)
    try? FileManager.default.removeItem(at: derivedDirectory)

    await CacheManager.clearCache(forBookId: bookId)
    await ContentProjectionNotifier.postBooksAndSeriesDidChange(
      bookIds: [bookId],
      instanceId: instanceId,
      reason: .content
    )
    await SyncService.postSidebarProjectionDidChange(instanceId: instanceId)
    await DashboardSectionRefreshNotifier.postAll(
      source: .manual, reason: "Local book deleted")
  }

  static func markAsRead(bookId: String) async throws {
    let database = try await DatabaseOperator.database()
    guard
      let item = try await database.fetchBookDisplayItem(
        bookId: bookId, instanceId: LocalInstance.instanceId)
    else { return }

    let lastPage = item.book.media.pagesCount
    await database.updateReadingProgress(bookId: bookId, page: lastPage, completed: true)
    await postReadStatusChange(bookId: bookId, seriesId: item.book.seriesId)
  }

  static func markAsUnread(bookId: String) async throws {
    let database = try await DatabaseOperator.database()
    guard
      let item = try await database.fetchBookDisplayItem(
        bookId: bookId, instanceId: LocalInstance.instanceId)
    else { return }

    await database.clearReadingProgress(bookId: bookId)
    await postReadStatusChange(bookId: bookId, seriesId: item.book.seriesId)
  }

  private static func postReadStatusChange(bookId: String, seriesId: String) async {
    await ContentProjectionNotifier.postBookAndSeriesDidChange(
      bookId: bookId,
      seriesId: seriesId,
      reason: .readingProgress
    )
    await DashboardSectionRefreshNotifier.postReadStatusChanged(
      source: .manual,
      reason: "Local book read status changed"
    )
  }
}
