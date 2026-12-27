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

  static func markAsRead(bookId: String, showsNotification: Bool = true) async throws {
    let database = try await DatabaseOperator.database()
    guard
      let item = try await database.fetchBookDisplayItem(
        bookId: bookId, instanceId: LocalInstance.instanceId)
    else { return }

    try await database.setReadStatus(.book(bookId), completed: true, instanceId: LocalInstance.instanceId)
    await postReadStatusChange(bookId: bookId, seriesId: item.book.seriesId)
    if showsNotification {
      ErrorManager.shared.notify(message: String(localized: "notification.book.markedRead"))
    }
  }

  static func markAsUnread(bookId: String, showsNotification: Bool = true) async throws {
    let database = try await DatabaseOperator.database()
    guard
      let item = try await database.fetchBookDisplayItem(
        bookId: bookId, instanceId: LocalInstance.instanceId)
    else { return }

    try await database.setReadStatus(.book(bookId), completed: false, instanceId: LocalInstance.instanceId)
    await postReadStatusChange(bookId: bookId, seriesId: item.book.seriesId)
    if showsNotification {
      ErrorManager.shared.notify(message: String(localized: "notification.book.markedUnread"))
    }
  }

  static func markSeriesAsRead(seriesId: String, showsNotification: Bool = true) async throws {
    try await setSeriesReadStatus(
      seriesId: seriesId, completed: true, showsNotification: showsNotification)
  }

  static func markSeriesAsUnread(seriesId: String, showsNotification: Bool = true) async throws {
    try await setSeriesReadStatus(
      seriesId: seriesId, completed: false, showsNotification: showsNotification)
  }

  private static func setSeriesReadStatus(
    seriesId: String,
    completed: Bool,
    showsNotification: Bool
  ) async throws {
    let database = try await DatabaseOperator.database()
    try await database.setReadStatus(.series(seriesId), completed: completed, instanceId: LocalInstance.instanceId)

    await ContentProjectionNotifier.postSeriesBooksDidChange(
      seriesId: seriesId,
      reason: .readingProgress
    )
    await DashboardSectionRefreshNotifier.postReadStatusChanged(
      source: .manual,
      reason: "Local series read status changed"
    )
    if showsNotification {
      ErrorManager.shared.notify(
        message: completed
          ? String(localized: "notification.series.markedRead")
          : String(localized: "notification.series.markedUnread")
      )
    }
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
