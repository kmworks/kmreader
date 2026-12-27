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

  static func books(session: InstanceSession, fetch: () async throws -> Page<Book>) async throws -> Page<Book> {
    let database = try await DatabaseOperator.database()
    return try await read(session: session) { snapshot in
      let page = try await fetch()
      try await database.applyCatalog(books: page.content, from: snapshot)
      return page
    }
  }

  static func series(session: InstanceSession, fetch: () async throws -> Page<Series>) async throws -> Page<Series> {
    let database = try await DatabaseOperator.database()
    return try await read(session: session) { snapshot in
      let page = try await fetch()
      try await database.applyCatalog(series: page.content, from: snapshot)
      return page
    }
  }
}
