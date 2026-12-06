//
// LocalEpubManifestItem.swift
//
//

import Foundation

nonisolated struct LocalEpubManifestItem: Sendable {
  let id: String
  let decodedPath: String
  let encodedHref: String
  let mediaType: String
  let properties: String
}
