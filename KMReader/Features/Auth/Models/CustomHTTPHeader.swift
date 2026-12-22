//
// CustomHTTPHeader.swift
//

import Foundation

/// One user-configured HTTP header for a single server address, e.g. a
/// Cloudflare Access service token pair. Values are secrets: they are
/// masked in the UI, never logged, and must stay out of any future
/// settings export.
nonisolated struct CustomHTTPHeader: Codable, Equatable, Hashable, Identifiable, Sendable {
  var id: UUID
  var name: String
  var value: String

  init(id: UUID = UUID(), name: String = "", value: String = "") {
    self.id = id
    self.name = name
    self.value = value
  }

  /// Headers the app sets itself; user values for these are rejected in
  /// the editor and ignored again when a request is built.
  static let reservedNames: Set<String> = [
    "accept",
    "authorization",
    "content-length",
    "content-type",
    "cookie",
    "host",
    "last-event-id",
    "user-agent",
    "x-api-key",
    "x-auth-token",
    "x-komga-email",
    "x-komga-password",
  ]

  var trimmedName: String {
    name.trimmingCharacters(in: .whitespacesAndNewlines)
  }

  var isReserved: Bool {
    Self.reservedNames.contains(trimmedName.lowercased())
  }

  /// RFC 9110 token characters; anything else would make URLSession drop
  /// or mangle the field.
  var hasValidName: Bool {
    let name = trimmedName
    guard !name.isEmpty else { return false }
    let tokenCharacters = CharacterSet(
      charactersIn: "!#$%&'*+-.^_`|~0123456789ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz")
    return name.unicodeScalars.allSatisfy { tokenCharacters.contains($0) }
  }

  var trimmedValue: String {
    value.trimmingCharacters(in: .whitespacesAndNewlines)
  }

  /// Field values must not contain control characters (e.g. a line break
  /// pasted from a wrapped token); URLSession would otherwise drop or reject
  /// the header.
  var hasValidValue: Bool {
    !trimmedValue.unicodeScalars.contains { CharacterSet.controlCharacters.contains($0) }
  }

  var isUsable: Bool {
    hasValidName && !isReserved && hasValidValue && !trimmedValue.isEmpty
  }

  /// Trimmed, usable headers with case-insensitive duplicate names removed
  /// (first occurrence wins).
  static func normalized(_ headers: [CustomHTTPHeader]) -> [CustomHTTPHeader] {
    var seen = Set<String>()
    var result: [CustomHTTPHeader] = []
    for header in headers where header.isUsable {
      let name = header.trimmedName
      guard seen.insert(name.lowercased()).inserted else { continue }
      result.append(
        CustomHTTPHeader(
          id: header.id,
          name: name,
          value: header.trimmedValue
        ))
    }
    return result
  }

  static func decode(_ rawValue: Any?) -> [CustomHTTPHeader] {
    guard let array = rawValue as? [[String: Any]] else { return [] }
    return normalized(
      array.compactMap { dict in
        guard let name = dict["name"] as? String,
          let value = dict["value"] as? String
        else { return nil }
        let id = (dict["id"] as? String).flatMap(UUID.init(uuidString:)) ?? UUID()
        return CustomHTTPHeader(id: id, name: name, value: value)
      })
  }

  static func encode(_ headers: [CustomHTTPHeader]) -> [[String: Any]] {
    normalized(headers).map { header in
      [
        "id": header.id.uuidString,
        "name": header.name,
        "value": header.value,
      ]
    }
  }
}
