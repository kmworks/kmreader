//
// DashboardOfflineQueueService.swift
//

import Foundation

/// Queues a dashboard section's books for offline reading.
/// Callers own starting the download queue and reporting the result.
enum DashboardOfflineQueueService {
  static let defaultLatestCount = 20

  static func queueLatestBooks(
    section: DashboardSection,
    libraryIds: [String],
    instanceId: String,
    count: Int = defaultLatestCount
  ) async throws -> DashboardOfflineQueueResult {
    guard section.supportsDownloadLatest, !instanceId.isEmpty else {
      return DashboardOfflineQueueResult(queuedCount: 0, foundBooks: false)
    }

    let page = try await section.fetchBooks(libraryIds: libraryIds, page: 0, size: count)
    let ids = page?.content.map(\.id) ?? []
    guard !ids.isEmpty else {
      return DashboardOfflineQueueResult(queuedCount: 0, foundBooks: false)
    }

    let queuedCount = try await DatabaseOperator.database().queueBooksOffline(
      bookIds: ids,
      instanceId: instanceId
    )
    await OfflineManager.shared.cancelPendingDeletions(forBookIds: ids, instanceId: instanceId)
    return DashboardOfflineQueueResult(queuedCount: queuedCount, foundBooks: true)
  }

  static func queueAllBooks(
    section: DashboardSection,
    libraryIds: [String],
    instanceId: String,
    pageSize: Int = 100
  ) async throws -> DashboardOfflineQueueResult {
    guard section.supportsDownloadAll, !instanceId.isEmpty else {
      return DashboardOfflineQueueResult(queuedCount: 0, foundBooks: false)
    }

    let database = try await DatabaseOperator.database()
    var pageIndex = 0
    var queuedCount = 0
    var foundBooks = false

    while let page = try await section.fetchBooks(
      libraryIds: libraryIds,
      page: pageIndex,
      size: pageSize
    ) {
      foundBooks = foundBooks || !page.content.isEmpty
      let ids = page.content.map(\.id)
      queuedCount += await database.queueBooksOffline(
        bookIds: ids,
        instanceId: instanceId
      )
      // Supersede staged cancellations per page so a slow or failed later page
      // cannot let a toast commit against books already queued.
      await OfflineManager.shared.cancelPendingDeletions(forBookIds: ids, instanceId: instanceId)

      guard !page.last else { break }
      pageIndex += 1
    }

    return DashboardOfflineQueueResult(queuedCount: queuedCount, foundBooks: foundBooks)
  }
}
