//
// ProtectedAccessGate.swift
//

/// Whether the current instance may render, as decided by `ProtectedAccessController`.
enum ProtectedAccessGate: Equatable {
  /// Deciding, or authenticating, before the instance may render.
  case checking(instanceId: String?)
  case unlocked(instanceId: String)
  /// A protected server left in the background; it stays mounted under the
  /// cover. `promptsOnReturn` asks for authentication once on the next return.
  case locked(instanceId: String, promptsOnReturn: Bool)
  case unlocking(instanceId: String)
  /// Switching to the local library; the instance id is unstable until it ends.
  case switching
}
