//
// LocalInstance.swift
//
//

import Foundation

/// Identity constants for the built-in, server-less local library instance.
nonisolated enum LocalInstance {
  static let id = UUID(uuid: (0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 1))
  static let instanceId = id.uuidString
  static let defaultLibraryId = "local-default"
}
