//
// ServerConnectionState.swift
//
//

import Foundation

/// Connectivity state of the active instance.
///
/// `localOnly` is derived from the active instance's identity and never
/// persisted as the stored Komga state, so switching between a local library
/// and a Komga server preserves the server's own connection state.
nonisolated enum ServerConnectionState: String, Sendable {
  case online
  case offlineManual
  case offlineAuto
  case localOnly

  var isOffline: Bool {
    self != .online
  }

  /// Whether services other than the Komga server may be reached. The local
  /// library has no server to lose, so only a Komga server's offline mode
  /// forbids them.
  var allowsExternalServices: Bool {
    switch self {
    case .online, .localOnly: return true
    case .offlineManual, .offlineAuto: return false
    }
  }

  var allowsAutomaticRecovery: Bool {
    self == .offlineAuto
  }
}
