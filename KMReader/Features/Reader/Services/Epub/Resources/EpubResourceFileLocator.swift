import Foundation

/// Resolves an EPUB resource reference to a file inside the extracted WebPub root.
///
/// Extraction sanitizes path components (spaces and invalid characters become `-`),
/// so a literal `rootURL + relativePath` lookup is not enough: a chapter whose image
/// `src` still uses the publication's original spelling would fail to resolve. Every
/// consumer (the WebKit scheme handler, the CoreText loader, and the image viewer)
/// shares this lookup so they all accept the same books.
nonisolated enum EpubResourceFileLocator {
  static func fileURL(forRelativePath relativePath: String, rootURL: URL) -> URL? {
    let root = rootURL.standardizedFileURL.resolvingSymlinksInPath()
    guard let safePath = EpubResourceSafeRelativePath(relativePath) else { return nil }
    let direct = root.appendingPathComponent(safePath, isDirectory: false)
    if let existing = existingFile(at: direct, rootURL: root) { return existing }
    return sanitizedFile(at: direct, rootURL: root)
  }

  static func fileURL(forSource source: String, chapterURL: URL, rootURL: URL) -> URL? {
    let root = rootURL.standardizedFileURL.resolvingSymlinksInPath()
    let source = source.trimmingCharacters(in: .whitespacesAndNewlines)

    if source.hasPrefix(EpubResourceScheme.scheme + "://"),
      let schemeURL = URL(string: source),
      let relativePath = EpubResourceScheme.relativePath(from: schemeURL)
    {
      return fileURL(forRelativePath: relativePath, rootURL: root)
    }

    // `.path` ignores any fragment, so `chapter.xhtml#note` resolves to the file.
    guard let candidate = URL(string: source, relativeTo: chapterURL)?.absoluteURL,
      candidate.isFileURL
    else { return nil }

    let standardized = candidate.standardizedFileURL.resolvingSymlinksInPath()
    guard isInsideRoot(standardized, rootURL: root) else { return nil }
    if let existing = existingFile(at: standardized, rootURL: root) { return existing }
    return sanitizedFile(at: standardized, rootURL: root)
  }

  /// Archive-relative path of an already resolved file, used for manifest media-type
  /// lookup and for diagnostics. The path reflects the on-disk (possibly sanitized)
  /// spelling, which is what the reader can actually re-fetch.
  static func relativePath(for fileURL: URL, rootURL: URL) -> String? {
    let root = rootURL.standardizedFileURL.resolvingSymlinksInPath()
    let file = fileURL.standardizedFileURL.resolvingSymlinksInPath()
    let rootPath = root.path.hasSuffix("/") ? root.path : root.path + "/"
    guard file.path.hasPrefix(rootPath) else { return nil }
    let relative = String(file.path.dropFirst(rootPath.count))
    return EpubResourceSafeRelativePath(relative)
  }

  private static func existingFile(at fileURL: URL, rootURL: URL) -> URL? {
    let standardized = fileURL.standardizedFileURL.resolvingSymlinksInPath()
    guard isInsideRoot(standardized, rootURL: rootURL),
      FileManager.default.fileExists(atPath: standardized.path)
    else { return nil }
    return standardized
  }

  private static func sanitizedFile(at fileURL: URL, rootURL: URL) -> URL? {
    let standardized = fileURL.standardizedFileURL.resolvingSymlinksInPath()
    guard isInsideRoot(standardized, rootURL: rootURL) else { return nil }
    let rootPath = rootURL.path.hasSuffix("/") ? rootURL.path : rootURL.path + "/"
    let relativePath = standardized.path.dropFirst(rootPath.count)
    let components = relativePath.split(separator: "/").map(String.init)
    let sanitizedComponents = FileNameHelper.sanitizedWebPubComponents(components)
    guard !sanitizedComponents.isEmpty else { return nil }
    let sanitized = rootURL.appendingPathComponent(sanitizedComponents.joined(separator: "/"))
    return existingFile(at: sanitized, rootURL: rootURL)
  }

  private static func isInsideRoot(_ fileURL: URL, rootURL: URL) -> Bool {
    let rootPath = rootURL.path.hasSuffix("/") ? rootURL.path : rootURL.path + "/"
    return fileURL.path.hasPrefix(rootPath)
  }
}
