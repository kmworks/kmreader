import Foundation

/// Immutable validation token for one attempt, including all of its pages.
nonisolated struct CatalogSnapshot: Sendable {
  struct Invalidated: Error {}

  let session: InstanceSession
  let revision: UUID?
  let progressRevision: UInt64
  let started = ContinuousClock.now
  var instanceId: String { session.instanceId }

  static func read<T>(
    session: InstanceSession,
    isolation: isolated (any Actor)? = #isolation,
    _ operation: (CatalogSnapshot) async throws -> T
  ) async throws -> T {
    let snapshot = try await ProgressSyncService.shared.catalogSnapshot(session: session)
    do {
      return try await operation(snapshot)
    } catch is Invalidated {
      let fresh = try await ProgressSyncService.shared.catalogSnapshot(session: session)
      return try await operation(fresh)
    }
  }
}
