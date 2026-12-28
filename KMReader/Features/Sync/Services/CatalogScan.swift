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
    return try await CatalogSnapshot.read(session: session, isolation: isolation) { snapshot in
      try await operation(Self(snapshot: snapshot, changes: changes))
    }
  }

  @discardableResult
  func apply(to database: DatabaseOperator, books: [Book] = [], series: [Series] = []) async throws -> CatalogBookMerge
  {
    let result = try await database.applyCatalog(books: books, series: series, from: snapshot)
    await changes.record(affected: result.refresh, resolved: result.resolved)
    return result.books
  }

  func finishSeries(_ members: SeriesMembership, database: DatabaseOperator) async throws {
    let result = try await database.applySeriesProgress(members, from: snapshot)
    await changes.record(affected: Set(members.statuses.keys), resolved: result.accepted)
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
