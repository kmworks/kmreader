//
// LocalSourceKind.swift
//
//

import Foundation

nonisolated enum LocalSourceKind: String, Codable, Sendable {
  /// Files copied into the app's managed `Documents/LocalLibrary/` directory.
  case managed
  /// User-owned folder referenced in place through a security-scoped bookmark.
  case folder
}
