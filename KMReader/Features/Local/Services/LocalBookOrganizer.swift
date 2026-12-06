//
// LocalBookOrganizer.swift
//
//

import Foundation

/// Local-only book actions (read status, deleting managed files and records).
@MainActor
enum LocalBookOrganizer {
  static func deleteBook(bookId: String) async throws {
    try await LocalLibraryReconciler.shared.deleteBook(bookId: bookId)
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

  static func markSeriesAsRead(seriesId: String) async throws {
    try await setSeriesReadStatus(seriesId: seriesId, completed: true)
  }

  static func markSeriesAsUnread(seriesId: String) async throws {
    try await setSeriesReadStatus(seriesId: seriesId, completed: false)
  }

  private static func setSeriesReadStatus(seriesId: String, completed: Bool) async throws {
    let instanceId = LocalInstance.instanceId
    let database = try await DatabaseOperator.database()
    let books = try await database.fetchBooksForLocalSeries(
      instanceId: instanceId, seriesId: seriesId)
    guard !books.isEmpty else { return }

    if completed {
      for book in books where !book.isCompleted {
        await database.updateReadingProgress(
          bookId: book.id, page: book.media.pagesCount, completed: true)
      }
    } else {
      for book in books where book.hasStartedReading {
        await database.clearReadingProgress(bookId: book.id)
      }
    }

    await ContentProjectionNotifier.postSeriesBooksDidChange(
      seriesId: seriesId,
      reason: .readingProgress
    )
    await DashboardSectionRefreshNotifier.postReadStatusChanged(
      source: .manual,
      reason: "Local series read status changed"
    )
    ErrorManager.shared.notify(
      message: completed
        ? String(localized: "notification.series.markedRead")
        : String(localized: "notification.series.markedUnread")
    )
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
