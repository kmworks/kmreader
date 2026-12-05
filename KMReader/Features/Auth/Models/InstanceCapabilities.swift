//
// InstanceCapabilities.swift
//
//

import Foundation

/// Semantic capabilities of the active instance, derived from its identity,
/// account role, connection state, and server profile.
nonisolated struct InstanceCapabilities: Equatable, Sendable {
  let isLocal: Bool
  let isAdmin: Bool
  let isOnline: Bool
  let profile: ServerProfile?

  init(current: Current, connectionState: ServerConnectionState, profile: ServerProfile?) {
    self.isLocal = current.isLocal
    self.isAdmin = current.isAdmin
    self.isOnline = !connectionState.isOffline
    self.profile = current.isLocal ? nil : profile
  }

  /// Server administration: server info, tasks, sessions, media analysis,
  /// library scanner settings, deleting files from the server's disk.
  var canManageServer: Bool {
    isAdmin && !isLocal
  }

  /// Server administration that also requires a reachable server.
  var canAdministerOnline: Bool {
    canManageServer && isOnline
  }

  /// Ownership/moderation of user content such as collections and lists.
  var canModerateContent: Bool {
    isAdmin || isLocal
  }

  /// Server download queue. Local library files are already on device.
  var canDownloadOffline: Bool {
    !isLocal
  }

  var canSync: Bool {
    !isLocal && isOnline
  }

  var canManageLocalLibrary: Bool {
    isLocal
  }

  func supports(_ feature: ServerFeature) -> Bool {
    !isLocal && profile?.supports(feature) == true
  }
}

extension Current {
  var capabilities: InstanceCapabilities {
    InstanceCapabilities(
      current: self,
      connectionState: AppConfig.connectionState,
      profile: ServerProfileService.profile(instanceId: instanceId)
    )
  }
}

extension AppConfig {
  static nonisolated var capabilities: InstanceCapabilities {
    let current = current
    return InstanceCapabilities(
      current: current,
      connectionState: connectionState,
      profile: ServerProfileService.profile(instanceId: current.instanceId)
    )
  }
}
