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
  let roles: Set<UserRole>
  let profile: ServerProfile?

  init(current: Current, connectionState: ServerConnectionState, profile: ServerProfile?) {
    self.isLocal = current.isLocal
    self.isAdmin = current.isAdmin
    self.isOnline = !connectionState.isOffline
    self.roles = Set(current.userRoles)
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

  /// Server file downloads (`FILE_DOWNLOAD` role). Komga checks this role
  /// independently of `ADMIN`. Local library files are already on device.
  var canDownloadOffline: Bool {
    !isLocal && roles.contains(.fileDownload)
  }

  /// Online page streaming (`PAGE_STREAMING` role), checked independently of `ADMIN`.
  var canStreamPages: Bool {
    !isLocal && roles.contains(.pageStreaming)
  }

  /// Whether the account can read books that are not already on device.
  var canReadOnline: Bool {
    canStreamPages || canDownloadOffline
  }

  /// Whether DIVINA should download a book before reading it, given the
  /// offline-first preference and server roles. Falls back to streaming when
  /// downloads are not granted, and to downloading when streaming is not granted.
  func shouldDownloadBeforeReading(preferOfflineFirst: Bool) -> Bool {
    guard !isLocal else { return false }
    if preferOfflineFirst && canDownloadOffline { return true }
    return !canStreamPages && canDownloadOffline
  }

  /// Permission required to save a book for offline reading: page-by-page
  /// downloads use the streaming endpoint, everything else downloads the file.
  func canDownload(_ kind: DownloadContentKind) -> Bool {
    switch kind {
    case .pages:
      return canStreamPages
    case .archiveImages, .epubWebPub, .epubDivina, .pdf:
      return canDownloadOffline
    }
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
