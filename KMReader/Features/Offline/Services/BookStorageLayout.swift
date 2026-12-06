//
// BookStorageLayout.swift
//
//

import Foundation
import UniformTypeIdentifiers

/// Single source of truth for on-disk book directories, archive path
/// normalization, WebPub resource mapping, and offline sidecar files.
nonisolated enum BookStorageLayout {
  static let directoryName = "OfflineBooks"
  static let epubFileName = "book.epub"
  static let pdfFileName = "book.pdf"
  static let archivePagesFileName = ".archive-pages.json"
  static let webPubManifestFileName = ".webpub-manifest.json"
  static let pdfPreparationStampFileName = ".pdf-prepared.stamp"
  private static let pdfPreparationStampVersion = "prepared-v4"

  static func pdfPreparationCompletionFlag(
    renderQuality: PdfOfflineRenderQuality,
    sourceStamp: String? = nil
  ) -> String {
    let base = "\(pdfPreparationStampVersion)-\(renderQuality.rawValue)"
    guard let sourceStamp, !sourceStamp.isEmpty else { return base }
    return "\(base)-\(sourceStamp)"
  }

  /// APFS inode for detecting same-volume `mv` swaps where size and mtime stay identical.
  static func fileInode(for url: URL) -> Int64? {
    let attrs = try? FileManager.default.attributesOfItem(atPath: url.path)
    return (attrs?[.systemFileNumber] as? NSNumber)?.int64Value
  }

  /// Size + millisecond mtime fingerprint of a local source file.
  static func sourceModificationStamp(for url: URL) -> String? {
    guard
      let values = try? url.resourceValues(forKeys: [
        .fileSizeKey, .contentModificationDateKey,
      ]), let size = values.fileSize, let mtime = values.contentModificationDate
    else { return nil }
    return "\(size):\(Int64((mtime.timeIntervalSince1970 * 1000).rounded()))"
  }

  // MARK: - Directories

  /// Prepared once per launch: migrates any legacy Documents/OfflineBooks
  /// directory, creates the base directory, and excludes it from backups.
  private static let preparedBaseDirectory: URL = {
    let supportDirectory =
      (try? AppStorageDirectory.supportDirectory()) ?? FileManager.default.temporaryDirectory
    let base = supportDirectory.appendingPathComponent(directoryName, isDirectory: true)
    migrateLegacyDirectoryIfNeeded(to: base)
    ensureDirectoryExists(at: base)
    excludeFromBackupIfNeeded(at: base)
    return base
  }()

  static func baseDirectory() -> URL {
    preparedBaseDirectory
  }

  /// Namespaced directory for a specific instance's offline books (creates it).
  static func offlineDirectory(for instanceId: String) -> URL {
    let url = offlineDirectoryURL(for: instanceId)
    ensureDirectoryExists(at: url)
    excludeFromBackupIfNeeded(at: url)
    return url
  }

  /// On-disk location for an instance's offline books. Never creates it.
  static func offlineDirectoryURL(for instanceId: String) -> URL {
    let sanitized = instanceId.isEmpty ? "default" : instanceId
    return baseDirectory().appendingPathComponent(sanitized, isDirectory: true)
  }

  /// Creating write-path accessor for a book's offline directory.
  static func bookDirectory(instanceId: String, bookId: String) -> URL {
    let url = offlineDirectory(for: instanceId)
      .appendingPathComponent(bookId, isDirectory: true)
    ensureDirectoryExists(at: url)
    excludeFromBackupIfNeeded(at: url)
    return url
  }

  /// On-disk location for a book's offline files. Never creates it.
  static func bookDirectoryURL(instanceId: String, bookId: String) -> URL {
    offlineDirectoryURL(for: instanceId)
      .appendingPathComponent(bookId, isDirectory: true)
  }

  /// Root of the server-less managed library in `Documents/LocalLibrary/`.
  /// Unlike `OfflineBooks`, originals here are user-owned and stay included in
  /// device backups. Never creates the directory.
  static func localLibraryDirectoryURL() -> URL {
    let documents =
      FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first
      ?? FileManager.default.temporaryDirectory
    return documents.appendingPathComponent("LocalLibrary", isDirectory: true)
  }

  /// Creating write-path accessor for the managed local library root.
  static func localLibraryDirectory() throws -> URL {
    let url = localLibraryDirectoryURL()
    try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    return url
  }

  /// Remove all offline downloads for a specific instance.
  static func removeOfflineData(for instanceId: String) {
    let url = offlineDirectoryURL(for: instanceId)
    try? FileManager.default.removeItem(at: url)
  }

  static func webPubRootDirectoryURL(bookDir: URL) -> URL {
    bookDir.appendingPathComponent("webpub", isDirectory: true)
  }

  // MARK: - WebPub & Archive Paths

  static func webPubResourceURL(root: URL, href: String) -> URL {
    let relativePath = webPubRelativePath(from: href)
    return root.appendingPathComponent(relativePath, isDirectory: false)
  }

  /// Whether `url` resolves strictly inside `root` (never `root` itself or a sibling).
  static func isContained(_ url: URL, in root: URL) -> Bool {
    let rootPath = root.standardizedFileURL.path
    let targetPath = url.standardizedFileURL.path
    return targetPath.hasPrefix(rootPath + "/")
  }

  // Legacy downloads used the full resource URL as the relative path. Resolve
  // that layout only when a resource is requested; new extractions use canonical paths.
  static func resolvedWebPubResourceURL(root: URL, href: String) -> URL {
    let destination = webPubResourceURL(root: root, href: href)
    guard isContained(destination, in: root) else { return root }
    if FileManager.default.fileExists(atPath: destination.path) { return destination }
    let legacy = legacyWebPubResourceURL(root: root, href: href)
    guard isContained(legacy, in: root) else { return destination }
    return FileManager.default.fileExists(atPath: legacy.path) ? legacy : destination
  }

  static func legacyWebPubResourceURL(root: URL, href: String) -> URL {
    root.appendingPathComponent(legacyWebPubRelativePath(from: href))
  }

  private static func webPubRelativePath(from href: String) -> String {
    if let resourcePath = manifestResourcePath(from: href),
      let normalizedPath = normalizeArchivePath(resourcePath)
    {
      let components = normalizedPath.split(separator: "/").map(String.init)
      let sanitized = FileNameHelper.sanitizedWebPubComponents(components)
      if !sanitized.isEmpty {
        return sanitized.joined(separator: "/")
      }
    }

    return legacyWebPubRelativePath(from: href)
  }

  private static func legacyWebPubRelativePath(from href: String) -> String {
    let cleaned = href.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !cleaned.isEmpty else {
      return FileNameHelper.sanitizedFileName("resource", defaultBaseName: "resource")
    }

    let hrefURL = URL(string: cleaned)
    let urlPath = hrefURL?.path ?? ""
    let rawPath = urlPath.isEmpty ? cleaned : urlPath
    let trimmedPath = rawPath.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
    let components = trimmedPath.split(separator: "/").map(String.init)

    var sanitized = components.enumerated().compactMap { index, component -> String? in
      if component == "." || component == ".." {
        return nil
      }
      let fallback = index == components.count - 1 ? "resource" : "dir"
      return FileNameHelper.sanitizedPathComponent(component, fallback: fallback)
    }

    if sanitized.isEmpty {
      return FileNameHelper.sanitizedFileName("resource", defaultBaseName: "resource")
    }

    let query = URLComponents(string: cleaned)?.query
    if let query, !query.isEmpty {
      let suffix = "--q-" + FileNameHelper.sanitizedPathComponent(query, fallback: "q")
      sanitized[sanitized.count - 1] += suffix
    }

    return sanitized.joined(separator: "/")
  }

  static func manifestResourcePath(from href: String) -> String? {
    let trimmed = href.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty else { return nil }

    var path = URLComponents(string: trimmed)?.path ?? trimmed
    if let range = path.range(of: "/resource/", options: .backwards) {
      path = String(path[range.upperBound...])
    }

    let withoutFragment = path.split(separator: "#", maxSplits: 1).first.map(String.init) ?? path
    let withoutQuery =
      withoutFragment.split(separator: "?", maxSplits: 1).first.map(String.init) ?? withoutFragment
    let decodedPath = withoutQuery.removingPercentEncoding ?? withoutQuery
    return decodedPath.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
  }

  static func normalizeArchivePath(_ path: String) -> String? {
    // Komga's archive extractors may decode malformed path bytes as `?`, while
    // Swift can surface U+FFFD. Normalize that replacement marker before
    // comparing server page paths with local archive entries.
    let path = path.replacingOccurrences(of: "\u{FFFD}", with: "?")

    // Treat both `/` and `\` as separators. CBR archives created on Windows tooling
    // use backslashes inside entry paths, and Komga returns those verbatim in
    // `BookPage.fileName`. libarchive normalizes RAR `\` to `/` when extracting, so
    // matching the dictionary key and the staged relative path requires both sides
    // to canonicalize to the same form.
    let components =
      path
      .split(whereSeparator: { $0 == "/" || $0 == "\\" })
      .map(String.init)
    guard !components.isEmpty else { return nil }

    var normalized: [String] = []
    for component in components {
      switch component {
      case "", ".":
        continue
      case "..":
        guard !normalized.isEmpty else { return nil }
        normalized.removeLast()
      default:
        normalized.append(component)
      }
    }

    guard !normalized.isEmpty else { return nil }
    return normalized.joined(separator: "/")
  }

  static func requiredArchivePaths(for pages: [BookPage]) throws -> Set<String> {
    var requiredPaths: Set<String> = []
    for page in pages {
      guard let normalizedPath = normalizeArchivePath(page.fileName) else {
        throw AppErrorType.invalidFileURL(url: page.fileName)
      }
      requiredPaths.insert(normalizedPath)
    }
    return requiredPaths
  }

  static func existingEpubFileURL(in bookDir: URL) -> URL? {
    let file = bookDir.appendingPathComponent(epubFileName)
    return FileManager.default.fileExists(atPath: file.path) ? file : nil
  }

  static func existingImageArchiveFileURL(in bookDir: URL) -> URL? {
    let formats: [DownloadedImageArchiveFormat] = [.cbz, .cbr]
    return
      formats
      .map { bookDir.appendingPathComponent($0.fileName) }
      .first { FileManager.default.fileExists(atPath: $0.path) }
  }

  static func existingArchivedPageSourceURL(in bookDir: URL) -> URL? {
    existingImageArchiveFileURL(in: bookDir) ?? existingEpubFileURL(in: bookDir)
  }

  static func offlinePageImageFileURLs(bookDir: URL, page: BookPage) -> [URL] {
    let preferredExtension = page.detectedUTType?.preferredFilenameExtension?.lowercased() ?? "jpg"
    let fallbackExtension = (page.fileName as NSString).pathExtension.lowercased()
    let extensions =
      ([preferredExtension, fallbackExtension].filter { !$0.isEmpty } + ["png", "jpg"])
      .reduce(into: [String]()) { result, fileExtension in
        if !result.contains(fileExtension) {
          result.append(fileExtension)
        }
      }

    return extensions.map { fileExtension in
      renderedPageFileURL(bookDir: bookDir, pageNumber: page.number, fileExtension: fileExtension)
    }
  }

  static func renderedPageFileURL(
    bookDir: URL, pageNumber: Int, fileExtension: String = "png"
  ) -> URL {
    bookDir.appendingPathComponent("page-\(pageNumber).\(fileExtension)")
  }

  private static func pageDerivativeFileURLs(bookDir: URL, pageNumber: Int) -> [URL] {
    ["png", "jpg", "jpeg"].map {
      bookDir.appendingPathComponent("page-\(pageNumber)@2x.\($0)")
    }
  }

  @discardableResult
  static func storeRenderedPageImage(
    data: Data,
    bookDir: URL,
    pageNumber: Int,
    replaceExisting: Bool
  ) -> URL? {
    ensureDirectoryExists(at: bookDir)
    let file = renderedPageFileURL(bookDir: bookDir, pageNumber: pageNumber)
    if FileManager.default.fileExists(atPath: file.path), !replaceExisting {
      return file
    }
    do {
      try data.write(to: file, options: .atomic)
      excludeFromBackupIfNeeded(at: file)
      return file
    } catch {
      AppLogger(.offline).error(
        "❌ Failed to store rendered page image \(file.lastPathComponent): \(error)")
      return nil
    }
  }

  static func clearPageDerivatives(bookDir: URL, pageNumber: Int) {
    for fileURL in pageDerivativeFileURLs(bookDir: bookDir, pageNumber: pageNumber)
    where FileManager.default.fileExists(atPath: fileURL.path) {
      do {
        try FileManager.default.removeItem(at: fileURL)
      } catch {
        AppLogger(.offline).error(
          "❌ Failed to remove page derivative \(fileURL.lastPathComponent): \(error)")
      }
    }
  }

  // MARK: - Inspection & Sidecars

  static func calculateDirectorySize(_ url: URL) throws -> Int64 {
    guard
      let enumerator = FileManager.default.enumerator(
        at: url,
        includingPropertiesForKeys: [.fileSizeKey, .isDirectoryKey],
        options: [.skipsHiddenFiles]
      )
    else {
      return 0
    }

    var total: Int64 = 0
    for case let fileURL as URL in enumerator {
      let attrs = try fileURL.resourceValues(forKeys: [.fileSizeKey, .isDirectoryKey])
      if attrs.isDirectory == false {
        total += Int64(attrs.fileSize ?? 0)
      }
    }
    return total
  }

  /// Whether the directory tree holds at least one file; a missing directory holds
  /// none. Throws when any directory in the tree cannot be read, because callers
  /// take `false` as permission to delete. Reads each level in one call instead of
  /// keeping a directory enumerator open, so scanning many book directories in a
  /// row holds no file descriptors between calls.
  static func directoryContainsFiles(_ url: URL) throws -> Bool {
    let entries: [URL]
    do {
      entries = try FileManager.default.contentsOfDirectory(
        at: url,
        includingPropertiesForKeys: [.isDirectoryKey],
        options: [.skipsHiddenFiles]
      )
    } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
      return false
    }

    var subdirectories: [URL] = []
    for entry in entries {
      guard try entry.resourceValues(forKeys: [.isDirectoryKey]).isDirectory == true else {
        return true
      }
      subdirectories.append(entry)
    }

    for subdirectory in subdirectories where try directoryContainsFiles(subdirectory) {
      return true
    }
    return false
  }

  static func directoryContainsPageImages(_ url: URL) -> Bool {
    guard
      let fileURLs = try? FileManager.default.contentsOfDirectory(
        at: url,
        includingPropertiesForKeys: [.isRegularFileKey],
        options: [.skipsHiddenFiles]
      )
    else {
      return false
    }

    return fileURLs.contains { fileURL in
      guard fileURL.lastPathComponent.hasPrefix("page-") else { return false }
      return (try? fileURL.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true
    }
  }

  static func writeArchivePagesSidecar(
    _ pages: [BookPage],
    to bookDir: URL
  ) throws {
    ensureDirectoryExists(at: bookDir)
    let fileURL = bookDir.appendingPathComponent(archivePagesFileName)
    let data = try JSONEncoder().encode(pages)
    try data.write(to: fileURL, options: [.atomic])
    excludeFromBackupIfNeeded(at: fileURL)
  }

  static func readArchivePagesSidecar(from bookDir: URL) throws -> [BookPage] {
    let fileURL = bookDir.appendingPathComponent(archivePagesFileName)
    let data = try Data(contentsOf: fileURL)
    return try JSONDecoder().decode([BookPage].self, from: data)
  }

  static func writeWebPubManifestSidecar(
    _ manifest: WebPubPublication,
    to bookDir: URL
  ) throws {
    ensureDirectoryExists(at: bookDir)
    let fileURL = bookDir.appendingPathComponent(webPubManifestFileName)
    let data = try JSONEncoder().encode(manifest)
    try data.write(to: fileURL, options: [.atomic])
    excludeFromBackupIfNeeded(at: fileURL)
  }

  static func readWebPubManifestSidecar(from bookDir: URL) throws -> WebPubPublication {
    let fileURL = bookDir.appendingPathComponent(webPubManifestFileName)
    let data = try Data(contentsOf: fileURL)
    return try JSONDecoder().decode(WebPubPublication.self, from: data)
  }

  // MARK: - File System Helpers

  static func ensureDirectoryExists(at url: URL) {
    try? AppStorageDirectory.ensureDirectoryExists(at: url)
  }

  static func excludeFromBackupIfNeeded(at url: URL) {
    var values = URLResourceValues()
    values.isExcludedFromBackup = true
    var target = url
    try? target.setResourceValues(values)
  }

  private static func migrateLegacyDirectoryIfNeeded(to destination: URL) {
    let legacy = legacyBaseDirectory()
    var legacyIsDirectory: ObjCBool = false
    guard FileManager.default.fileExists(atPath: legacy.path, isDirectory: &legacyIsDirectory),
      legacyIsDirectory.boolValue
    else {
      return
    }

    var destinationIsDirectory: ObjCBool = false
    let destinationExists = FileManager.default.fileExists(
      atPath: destination.path, isDirectory: &destinationIsDirectory)

    if !destinationExists {
      if (try? FileManager.default.moveItem(at: legacy, to: destination)) != nil {
        return
      }
    } else if destinationIsDirectory.boolValue, isDirectoryEmpty(at: destination) {
      do {
        try FileManager.default.removeItem(at: destination)
        try FileManager.default.moveItem(at: legacy, to: destination)
        return
      } catch {
        // Fall back to merge.
      }
    }

    mergeDirectoryContents(from: legacy, to: destination)
    if isDirectoryEmpty(at: legacy) {
      try? FileManager.default.removeItem(at: legacy)
    }
  }

  private static func legacyBaseDirectory() -> URL {
    let documentsDir =
      FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first
      ?? FileManager.default.temporaryDirectory
    return documentsDir.appendingPathComponent(directoryName, isDirectory: true)
  }

  private static func mergeDirectoryContents(from source: URL, to destination: URL) {
    guard
      let items = try? FileManager.default.contentsOfDirectory(
        at: source,
        includingPropertiesForKeys: [.isDirectoryKey],
        options: [.skipsHiddenFiles]
      )
    else {
      return
    }

    for item in items {
      let destinationURL = destination.appendingPathComponent(item.lastPathComponent)
      var sourceIsDirectory: ObjCBool = false
      FileManager.default.fileExists(atPath: item.path, isDirectory: &sourceIsDirectory)

      var destinationIsDirectory: ObjCBool = false
      let destinationExists = FileManager.default.fileExists(
        atPath: destinationURL.path, isDirectory: &destinationIsDirectory)

      if !destinationExists {
        try? FileManager.default.moveItem(at: item, to: destinationURL)
        excludeFromBackupIfNeeded(at: destinationURL)
        continue
      }

      if sourceIsDirectory.boolValue && destinationIsDirectory.boolValue {
        mergeDirectoryContents(from: item, to: destinationURL)
        if isDirectoryEmpty(at: item) {
          try? FileManager.default.removeItem(at: item)
        }
        continue
      }

      try? FileManager.default.removeItem(at: item)
    }
  }

  static func isDirectoryEmpty(at url: URL) -> Bool {
    guard let contents = try? FileManager.default.contentsOfDirectory(atPath: url.path) else {
      return false
    }
    return contents.isEmpty
  }
}
