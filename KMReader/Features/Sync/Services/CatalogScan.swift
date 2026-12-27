/// Each attempt reads against a fixed snapshot. Only committed effects survive a restart.
nonisolated struct CatalogScan: Sendable {
  let snapshot: CatalogSnapshot
  private let changes: CatalogSeriesChanges

  static func read<T>(
    session: InstanceSession,
    isolation: isolated (any Actor)? = #isolation,
    _ operation: (CatalogScan) async throws -> T
  ) async throws -> T {
    let changes = CatalogSeriesChanges()
    defer {
      Task(priority: .utility) { await changes.refresh(session: session) }
    }
    let snapshot = try await ProgressSyncService.shared.catalogSnapshot(session: session)
    do {
      return try await operation(Self(snapshot: snapshot, changes: changes))
    } catch is CatalogSnapshot.Invalidated {
      let fresh = try await ProgressSyncService.shared.catalogSnapshot(session: session)
      return try await operation(Self(snapshot: fresh, changes: changes))
    }
  }

  @discardableResult
  func apply(to database: DatabaseOperator, books: [Book] = [], series: [Series] = []) async throws -> Set<String> {
    let result = try await database.applyCatalog(books: books, series: series, from: snapshot)
    await changes.include(result.refresh)
    return result.deferred
  }

  func finishSeries(_ id: String, members: [String: ReadStatus], database: DatabaseOperator) async throws {
    _ = try await database.applySeriesProgress([id: members], from: snapshot)
    await changes.resolved(id)
  }

  static func books(session: InstanceSession, fetch: () async throws -> Page<Book>) async throws -> Page<Book> {
    try await read(session: session) { try await $0.books(fetch: fetch) }
  }

  static func series(session: InstanceSession, fetch: () async throws -> Page<Series>) async throws -> Page<Series> {
    try await read(session: session) { try await $0.series(fetch: fetch) }
  }

  func books(fetch: () async throws -> Page<Book>) async throws -> Page<Book> {
    let page = try await fetch()
    try await apply(to: DatabaseOperator.database(), books: page.content)
    return page
  }

  func series(fetch: () async throws -> Page<Series>) async throws -> Page<Series> {
    let page = try await fetch()
    try await apply(to: DatabaseOperator.database(), series: page.content)
    return page
  }
}
