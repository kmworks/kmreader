//
// BookDeletionService.swift
//
//

import Foundation

nonisolated enum BookDeletionService {
  static func deleteBook(_ item: BookDisplayItem) async throws {
    try await deleteBook(
      bookId: item.bookId,
      seriesId: item.seriesId,
      libraryId: item.book.libraryId
    )
  }

  static func deleteBook(
    _ book: Book,
    session: InstanceSession = .current
  ) async throws {
    try await deleteBook(
      bookId: book.id,
      seriesId: book.seriesId,
      libraryId: book.libraryId,
      session: session
    )
  }

  static func deleteBook(
    bookId: String,
    seriesId: String? = nil,
    libraryId: String? = nil,
    session: InstanceSession = .current
  ) async throws {
    let instanceId = session.instanceId
    let scope = await resolveScope(
      bookId: bookId,
      instanceId: instanceId,
      seriesId: seriesId,
      libraryId: libraryId
    )

    // Bound to `session`: a switch during the lookup above cancels the delete.
    try await BookService.deleteBook(bookId: bookId, session: session)

    await markBookUnavailable(bookId: bookId, instanceId: instanceId)
    await CacheManager.clearCache(forBookId: bookId)
    await ContentProjectionNotifier.postBookAndSeriesDidChange(
      bookId: bookId,
      instanceId: instanceId,
      seriesId: scope.seriesId,
      libraryId: scope.libraryId
    )
  }

  private static func markBookUnavailable(bookId: String, instanceId: String) async {
    guard let database = try? await DatabaseOperator.database() else { return }
    await database.markBookUnavailable(bookId: bookId, instanceId: instanceId)
  }

  private static func resolveScope(
    bookId: String,
    instanceId: String,
    seriesId: String?,
    libraryId: String?
  ) async -> (seriesId: String?, libraryId: String?) {
    if seriesId != nil, libraryId != nil {
      return (seriesId, libraryId)
    }

    guard
      let database = try? await DatabaseOperator.database(),
      let item = try? await database.fetchBookDisplayItem(bookId: bookId, instanceId: instanceId)
    else {
      return (seriesId, libraryId)
    }

    return (
      seriesId ?? item.seriesId,
      libraryId ?? item.book.libraryId
    )
  }
}
