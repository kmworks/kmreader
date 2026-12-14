//
// ProtectedServerLeaveBehavior.swift
//

import Foundation

/// What happens when the app is backgrounded while a protected server is active.
nonisolated enum ProtectedServerLeaveBehavior: String, CaseIterable, Sendable {
  case off
  case lock
  case switchServer

  var displayName: String {
    switch self {
    case .off:
      return String(localized: "Do Nothing")
    case .lock:
      return String(localized: "Lock")
    case .switchServer:
      return String(localized: "Switch Automatically")
    }
  }
}
