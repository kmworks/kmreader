//
// FileNameHelper.swift
//
//

import Foundation

enum FileNameHelper {
  nonisolated static func sanitizedFileName(_ originalName: String, defaultBaseName: String)
    -> String
  {
    let nsName = originalName as NSString
    let ext = nsName.pathExtension
    let base = nsName.deletingPathExtension

    let sanitizedBase = sanitizeComponent(base, fallback: defaultBaseName)
    let sanitizedExtension = sanitizeExtension(ext)

    guard !sanitizedExtension.isEmpty else {
      return sanitizedBase
    }

    return "\(sanitizedBase).\(sanitizedExtension)"
  }

  /// Sanitizes WebPub archive path components with the extraction fallbacks
  /// (`"dir"` for directories, `"resource"` for the leaf).
  nonisolated static func sanitizedWebPubComponents(_ components: [String]) -> [String] {
    components.enumerated().map { index, component in
      let fallback = index == components.count - 1 ? "resource" : "dir"
      return sanitizedPathComponent(component, fallback: fallback)
    }
  }

  /// Sanitizes one WebPub archive path component. Extraction and resource lookup
  /// must share this exact rule so a sanitized file resolves to the bytes on disk.
  nonisolated static func sanitizedPathComponent(_ value: String, fallback: String) -> String {
    let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
    let invalidCharacters = CharacterSet(charactersIn: "\\/:*?\"<>|")
    var sanitized = trimmed.components(separatedBy: invalidCharacters).joined(separator: "-")
    sanitized = sanitized.replacingOccurrences(of: " ", with: "-")

    while sanitized.contains("--") {
      sanitized = sanitized.replacingOccurrences(of: "--", with: "-")
    }

    // Trimming can turn " .." into a traversal component after archive checks.
    if sanitized.isEmpty || sanitized == "." || sanitized == ".." {
      return fallback
    }

    return sanitized
  }

  nonisolated private static func sanitizeComponent(_ value: String, fallback: String) -> String {
    let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
    let invalidCharacters = CharacterSet(charactersIn: "\\/:*?\"<>|")

    var sanitized = trimmed.components(separatedBy: invalidCharacters).joined(separator: "-")
    sanitized = sanitized.replacingOccurrences(of: " ", with: "-")

    while sanitized.contains("--") {
      sanitized = sanitized.replacingOccurrences(of: "--", with: "-")
    }

    if sanitized.isEmpty {
      return fallback
    }

    return sanitized
  }

  nonisolated private static func sanitizeExtension(_ value: String) -> String {
    let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
    let allowedCharacters = CharacterSet.alphanumerics
    let filtered = trimmed.unicodeScalars.filter { allowedCharacters.contains($0) }
    return String(filtered).lowercased()
  }
}
