//
// ServerFontService.swift
//
//

import CryptoKit
import Foundation

/// Imports fonts published by the Komga server (`/api/v1/fonts`) into the local
/// custom-font pipeline.
nonisolated enum ServerFontService {
  private static let supportedExtensions: Set<String> = ["ttf", "otf"]
  private static let pathSegmentAllowed: CharacterSet = {
    var allowed = CharacterSet.urlPathAllowed
    allowed.remove(charactersIn: "/?#%")
    return allowed
  }()

  static func fetchFamilies() async throws -> [String] {
    let families: [String] = try await APIClient.shared.request(path: "/api/v1/fonts/families")
    return families.sorted { $0.localizedCaseInsensitiveCompare($1) == .orderedAscending }
  }

  /// Prefix used for stored file names so two server families shipping
  /// identically named files (e.g. `Regular.ttf`) never overwrite each other.
  /// A short digest of the raw family name keeps distinct names with the same
  /// slug (such as "Foo Bar" and "Foo/Bar") apart.
  static func storagePrefix(for family: String) -> String {
    let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-_"))
    let cleaned = String(family.unicodeScalars.map { allowed.contains($0) ? Character($0) : "-" })
    let collapsed = cleaned.replacingOccurrences(of: "-+", with: "-", options: .regularExpression)
      .trimmingCharacters(in: CharacterSet(charactersIn: "-"))
    let slug = collapsed.isEmpty ? "font" : String(collapsed.prefix(48))
    let digest = SHA256.hash(data: Data(family.utf8)).prefix(4).map { String(format: "%02x", $0) }.joined()
    return "server-\(slug)-\(digest)-"
  }

  static func downloadPreferredFontFile(for family: String) async throws -> (
    temporaryURL: URL, fileName: String, cleanupDirectory: URL
  ) {
    let encodedFamily =
      family.addingPercentEncoding(withAllowedCharacters: pathSegmentAllowed) ?? family
    let cssResponse = try await APIClient.shared.requestData(
      path: "/api/v1/fonts/resource/\(encodedFamily)/css",
      headers: ["Accept": "text/css"]
    )
    guard let css = String(data: cssResponse.data, encoding: .utf8) else {
      throw AppErrorType.dataCorrupted(message: "Invalid font CSS response")
    }

    let candidates = parseCandidates(fromCSS: css)
      .sorted { lhs, rhs in
        if lhs.sortRank != rhs.sortRank { return lhs.sortRank < rhs.sortRank }
        let lhsIsTTF = lhs.fileName.lowercased().hasSuffix(".ttf")
        let rhsIsTTF = rhs.fileName.lowercased().hasSuffix(".ttf")
        if lhsIsTTF != rhsIsTTF {
          return lhsIsTTF
        }
        return lhs.fileName < rhs.fileName
      }
    guard let chosen = candidates.first else {
      throw AppErrorType.operationFailed(
        message: String(localized: "No compatible .ttf or .otf font found in this family."))
    }

    let encodedFile =
      chosen.fileName.addingPercentEncoding(withAllowedCharacters: pathSegmentAllowed)
      ?? chosen.fileName
    let fontResponse = try await APIClient.shared.requestData(
      path: "/api/v1/fonts/resource/\(encodedFamily)/\(encodedFile)"
    )

    let tempDirectory = FileManager.default.temporaryDirectory
      .appendingPathComponent("ServerFont-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: tempDirectory, withIntermediateDirectories: true)
    let tempFile = tempDirectory.appendingPathComponent(chosen.fileName)
    try fontResponse.data.write(to: tempFile, options: .atomic)
    return (tempFile, chosen.fileName, tempDirectory)
  }

  /// Parses Komga's generated `@font-face` blocks, keeping CoreText-compatible
  /// `.ttf`/`.otf` sources with their declared weight and style.
  static func parseCandidates(fromCSS css: String) -> [ServerFontFileCandidate] {
    guard
      let blockRegex = try? NSRegularExpression(
        pattern: #"@font-face\s*\{([^}]*)\}"#,
        options: [.caseInsensitive, .dotMatchesLineSeparators]
      ),
      let urlRegex = try? NSRegularExpression(
        pattern: #"url\(\s*['"]?([^'")]+)['"]?\s*\)"#,
        options: [.caseInsensitive]
      )
    else { return [] }

    let nsCSS = css as NSString
    let blocks = blockRegex.matches(in: css, range: NSRange(location: 0, length: nsCSS.length))
    var seen = Set<String>()
    var candidates: [ServerFontFileCandidate] = []

    for match in blocks {
      let body = nsCSS.substring(with: match.range(at: 1))
      let lowercasedBody = body.lowercased()
      let isBold =
        lowercasedBody.range(of: #"font-weight\s*:\s*bold\b"#, options: .regularExpression) != nil
        || lowercasedBody.range(of: #"font-weight\s*:\s*[6-9]00\b"#, options: .regularExpression) != nil
      let isItalic =
        lowercasedBody.range(of: #"font-style\s*:\s*(italic|oblique)\b"#, options: .regularExpression)
        != nil

      let nsBody = body as NSString
      let urls = urlRegex.matches(in: body, range: NSRange(location: 0, length: nsBody.length))
      for urlMatch in urls {
        let rawSource = nsBody.substring(with: urlMatch.range(at: 1))
          .trimmingCharacters(in: .whitespacesAndNewlines)
        let fileName = (rawSource as NSString).lastPathComponent
        let ext = (fileName as NSString).pathExtension.lowercased()
        guard !fileName.isEmpty, fileName != ".", fileName != "..",
          supportedExtensions.contains(ext), seen.insert(fileName).inserted
        else { continue }
        candidates.append(
          ServerFontFileCandidate(fileName: fileName, isBold: isBold, isItalic: isItalic))
      }
    }
    return candidates
  }
}
