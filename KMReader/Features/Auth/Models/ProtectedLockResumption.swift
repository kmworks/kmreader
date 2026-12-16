//
// ProtectedLockResumption.swift
//

/// What a locked protected server does when the app returns to the foreground.
enum ProtectedLockResumption: Equatable {
  /// Prompt for authentication once.
  case prompt
  /// Switch to the fallback server.
  case switchServer
  /// Wait for the user to pick an action on the cover.
  case manual
}
