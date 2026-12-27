import Foundation

/// A remote read and all its pages belong to the same revision of the local catalog.
nonisolated struct CatalogSnapshot: Sendable {
  struct Invalidated: Error {}

  let session: InstanceSession
  let revision: UUID?
  let progressRevision: UInt64
  var instanceId: String { session.instanceId }

  /// Retry the entire read once, including its pagination state. A second conflict
  /// propagates to the caller, leaving the last successfully committed marker intact.
  static func read<T>(
    session: InstanceSession,
    isolation: isolated (any Actor)? = #isolation,
    _ operation: (CatalogSnapshot) async throws -> T
  ) async throws -> T {
    let snapshot = try await ProgressSyncService.shared.catalogSnapshot(session: session)
    do {
      return try await operation(snapshot)
    } catch is Invalidated {
      return try await operation(ProgressSyncService.shared.catalogSnapshot(session: session))
    }
  }

  struct MissingSeriesProgress: Error {
    let seriesIds: Set<String>
  }

  /// A changed book alone cannot establish the status of uncached siblings.
  /// Resolve the entire affected set together, then validate and commit again.
  @discardableResult
  func apply(to database: DatabaseOperator, books: [Book] = [], series: [Series] = []) async throws -> Set<String> {
    do {
      return try await database.applyCatalog(books: books, series: series, from: self, members: [:])
    } catch let missing as MissingSeriesProgress {
      let members = try await SeriesService.readingMembers(
        seriesIds: missing.seriesIds, onlyStarted: true, session: session)
      do {
        return try await database.applyCatalog(books: books, series: series, from: self, members: members)
      } catch is MissingSeriesProgress {
        throw Invalidated()
      }
    }
  }

  static func books(session: InstanceSession, fetch: () async throws -> Page<Book>) async throws -> Page<Book> {
    let database = try await DatabaseOperator.database()
    return try await read(session: session) { snapshot in
      let page = try await fetch()
      try await snapshot.apply(to: database, books: page.content)
      return page
    }
  }

  static func series(session: InstanceSession, fetch: () async throws -> Page<Series>) async throws -> Page<Series> {
    let database = try await DatabaseOperator.database()
    return try await read(session: session) { snapshot in
      let page = try await fetch()
      try await snapshot.apply(to: database, series: page.content)
      return page
    }
  }
}
