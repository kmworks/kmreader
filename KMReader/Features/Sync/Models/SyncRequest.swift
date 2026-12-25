//
// SyncRequest.swift
//
//

import Foundation

nonisolated struct SyncRequest: Sendable {
  /// The session this sync belongs to. Leaving the server invalidates it and
  /// ends the sync at its next request.
  let session: InstanceSession
  let forceFullSync: Bool

  var instanceId: String { session.instanceId }
}
