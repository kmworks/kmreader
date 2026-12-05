//
// LocalEpubXMLSupport.swift
//
//

import Foundation

/// Shared XML helpers for local EPUB package, NCX, and Nav parsing.
nonisolated enum LocalEpubXMLSupport {
  /// Strips DOCTYPE declarations and replaces common HTML named entities so
  /// lenient XHTML/NCX documents (e.g. containing `&nbsp;`) still parse with
  /// Foundation's strict `XMLParser`.
  static func sanitizeXMLData(_ data: Data) -> Data {
    guard var text = String(data: data, encoding: .utf8) else { return data }
    if let doctypeRange = text.range(
      of: #"<!DOCTYPE[^>\[]*(\[[\s\S]*?\])?\s*>"#,
      options: .regularExpression
    ) {
      text.removeSubrange(doctypeRange)
    }

    let entities: [String: String] = [
      "nbsp": " ", "copy": "©", "reg": "®", "trade": "™", "mdash": "—", "ndash": "–",
      "hellip": "…", "ldquo": "“", "rdquo": "”", "lsquo": "‘", "rsquo": "’",
      "laquo": "«", "raquo": "»", "eacute": "é", "egrave": "è", "ecirc": "ê", "agrave": "à",
      "ccedil": "ç", "uuml": "ü", "ouml": "ö", "auml": "ä", "ntilde": "ñ", "szlig": "ß",
      "euro": "€", "pound": "£", "yen": "¥", "sect": "§", "para": "¶", "middot": "·",
      "deg": "°", "plusmn": "±", "times": "×", "divide": "÷",
    ]
    for (name, replacement) in entities {
      text = text.replacingOccurrences(of: "&\(name);", with: replacement)
    }
    return Data(text.utf8)
  }

  static func localName(_ elementName: String) -> String {
    elementName.components(separatedBy: ":").last ?? elementName
  }

  static func nonEmpty(_ value: String?) -> String? {
    guard let trimmed = value?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty
    else { return nil }
    return trimmed
  }

  static func cleanTitle(_ fileName: String) -> String {
    let base = (fileName as NSString).deletingPathExtension
    let cleaned = base.replacingOccurrences(of: "_", with: " ")
      .trimmingCharacters(in: .whitespacesAndNewlines)
    return cleaned.isEmpty ? fileName : cleaned
  }

  /// Resolves a relative href against its base directory and returns both the
  /// decoded archive path (without fragment) and the Komga-style href.
  static func resolveHref(
    _ href: String,
    relativeTo baseDir: String,
    keepFragment: Bool
  ) -> (decodedPath: String, encodedHref: String)? {
    let trimmed = href.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty else { return nil }
    let lower = trimmed.lowercased()
    if lower.hasPrefix("http://") || lower.hasPrefix("https://") || lower.hasPrefix("data:") {
      return nil
    }

    let fragment: String
    if let hashIndex = trimmed.firstIndex(of: "#") {
      fragment = keepFragment ? String(trimmed[hashIndex...]) : ""
    } else {
      fragment = ""
    }
    let pathPart =
      trimmed.split(separator: "#", maxSplits: 1, omittingEmptySubsequences: false).first.map(String.init) ?? trimmed
    guard !pathPart.isEmpty else { return nil }
    let decoded = pathPart.removingPercentEncoding ?? pathPart
    let combined =
      decoded.hasPrefix("/") || baseDir.isEmpty
      ? decoded
      : "\(baseDir)/\(decoded)"

    var segments: [String] = []
    for segment in combined.split(separator: "/", omittingEmptySubsequences: true) {
      if segment == "." { continue }
      if segment == ".." {
        if !segments.isEmpty { segments.removeLast() }
      } else {
        segments.append(String(segment))
      }
    }
    let decodedPath = segments.joined(separator: "/")
    guard !decodedPath.isEmpty else { return nil }

    var allowed = CharacterSet.alphanumerics
    allowed.insert(charactersIn: "-._~/")
    let encodedPath = decodedPath.addingPercentEncoding(withAllowedCharacters: allowed) ?? decodedPath
    return (decodedPath, encodedPath + fragment)
  }
}
