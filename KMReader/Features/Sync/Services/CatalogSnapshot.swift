import Foundation

/// Immutable validation token for one attempt, including all of its pages.
nonisolated struct CatalogSnapshot: Sendable {
  struct Invalidated: Error {}

  let session: InstanceSession
  let revision: UUID?
  let progressRevision: UInt64
  let started = ContinuousClock.now
  var instanceId: String { session.instanceId }
}
