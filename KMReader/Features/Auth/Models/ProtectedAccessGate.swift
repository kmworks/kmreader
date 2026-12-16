//
// ProtectedAccessGate.swift
//

/// Whether the current instance may render, as decided by `ProtectedAccessController`.
enum ProtectedAccessGate: Equatable {
  /// Deciding, or authenticating, before the instance may render.
  case checking
  case unlocked(instanceId: String, protected: Bool)
  /// A protected server left in the background; it stays mounted under the cover.
  case locked(instanceId: String, resumption: ProtectedLockResumption)
  /// Switching to the fallback server; the instance id is unstable until it ends.
  case switching
}
