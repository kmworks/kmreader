import Foundation

/// A remote read and all its pages belong to the same revision of the local catalog.
actor CatalogSnapshot {
  struct Invalidated: Error {}

  let session: InstanceSession
  let revision: UUID?
  let progressRevision: UInt64
  nonisolated var instanceId: String { session.instanceId }
  let started = ContinuousClock.now
  private var affectedSeries = Set<String>()

  init(session: InstanceSession, revision: UUID?, progressRevision: UInt64) {
    self.session = session
    self.revision = revision
    self.progressRevision = progressRevision
  }

  /// Retry the entire read once, including its pagination state. A second conflict
  /// propagates to the caller, leaving the last successfully committed marker intact.
  static func read<T>(
    session: InstanceSession,
    isolation: isolated (any Actor)? = #isolation,
    _ operation: (CatalogSnapshot) async throws -> T
  ) async throws -> T {
    var snapshot = try await ProgressSyncService.shared.catalogSnapshot(session: session)
    let result: T
    do {
      result = try await operation(snapshot)
    } catch is Invalidated {
      snapshot = try await ProgressSyncService.shared.catalogSnapshot(session: session)
      result = try await operation(snapshot)
    }
    await snapshot.refreshAffectedSeries()
    return result
  }

  @discardableResult
  func apply(to database: DatabaseOperator, books: [Book] = [], series: [Series] = []) async throws -> Set<String> {
    let result = try await database.applyCatalog(books: books, series: series, from: self)
    affectedSeries.formUnion(result.refresh)
    return result.deferred
  }

  /// A full series scan already has all the evidence needed for its count.
  func finishSeries(_ id: String, members: [String: ReadStatus], database: DatabaseOperator) async throws {
    _ = try await database.applySeriesProgress([id: members], from: self)
    affectedSeries.remove(id)
  }

  /// A secondary lookup must never delay or fail a book read. One scope
  /// covers all pages, so a series is requested at most once per scan.
  private func refreshAffectedSeries() {
    guard !affectedSeries.isEmpty, session.isActive, !Task.isCancelled else { return }
    Task(priority: .utility) { [affectedSeries] in
      await SyncService.refreshSeriesProgress(affectedSeries, snapshot: self)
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
