//
// BoundReaderSession.swift
//
//

import Foundation

/// The login a reader flow belongs to. Resolves the current session only while it
/// still belongs to that same login — the identity `APIClient.moveSession()` checks —
/// so a reader preserved across a refused server switch works again after rollback,
/// while switching servers or replacing the server's credentials refuses its requests.
@MainActor
struct BoundReaderSession: Equatable {
  let instanceId: String
  private let authMethod: AuthenticationMethod
  private let authToken: String

  init(current: Current = AppConfig.current) {
    self.instanceId = current.instanceId
    self.authMethod = current.authMethod
    self.authToken = current.authToken
  }

  var active: InstanceSession? {
    let current = APIClient.shared.session
    guard !instanceId.isEmpty,
      current.instanceId == instanceId,
      current.route.authMethod == authMethod,
      current.route.authToken == authToken,
      current.isActive
    else { return nil }
    return current
  }

  func require() throws -> InstanceSession {
    guard let active else { throw CancellationError() }
    return active
  }
}
