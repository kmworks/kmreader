//
// LocalEpubParser.swift
//
//

import Foundation

/// Parses local EPUB packages (`container.xml` → OPF + NCX/Nav TOC) into the
/// same `WebPubPublication` shape Komga serves, so the existing WebPub reader
/// and extractor work without a server.
nonisolated enum LocalEpubParser {
  struct ParsedEpub: Sendable {
    let metadata: ExtractedLocalBookMetadata
    let webPubManifest: WebPubPublication
  }

  @concurrent
  static func parse(fileURL: URL, fallbackTitle: String) async throws -> ParsedEpub {
    let entries = try ArchiveExtractionService.regularArchivePaths(
      in: fileURL,
      normalizePath: BookStorageLayout.normalizeArchivePath
    )
    try checkDRM(fileURL: fileURL, entries: entries)

    guard let containerOriginal = entries["META-INF/container.xml"],
      let containerData = try? ArchiveExtractionService.fileData(
        from: fileURL, entryPath: containerOriginal),
      let opfEntryPath = parseContainerPath(from: containerData),
      let opfOriginal = entries[opfEntryPath],
      let opfData = try? ArchiveExtractionService.fileData(from: fileURL, entryPath: opfOriginal)
    else {
      throw AppErrorType.dataCorrupted(message: "Invalid EPUB package (missing OPF).")
    }

    let opfDir = (opfEntryPath as NSString).deletingLastPathComponent
    let package = try LocalEpubOPFParser.parse(data: opfData, opfDir: opfDir)
    let manifestById = Dictionary(
      package.manifestItems.map { ($0.id, $0) },
      uniquingKeysWith: { first, _ in first }
    )

    var readingOrder: [WebPubLink] = []
    for idref in package.spineIdrefs {
      guard let item = manifestById[idref] else { continue }
      readingOrder.append(
        WebPubLink(
          href: item.encodedHref,
          title: nil,
          type: item.mediaType,
          rel: nil,
          templated: nil,
          properties: nil,
          height: nil,
          width: nil,
          children: nil
        )
      )
    }
    guard !readingOrder.isEmpty else {
      throw AppErrorType.dataCorrupted(message: "EPUB has no readable chapters.")
    }

    let spinePaths = Set(
      readingOrder.compactMap {
        $0.href.flatMap { BookStorageLayout.manifestResourcePath(from: $0) }
      })
    let coverPath = findCoverPath(package: package, manifestById: manifestById)
    var resources: [WebPubLink] = []
    var images: [WebPubLink] = []
    for item in package.manifestItems where !spinePaths.contains(item.decodedPath) {
      let isCover = item.decodedPath == coverPath
      let link = WebPubLink(
        href: item.encodedHref,
        title: nil,
        type: item.mediaType,
        rel: isCover ? "cover" : nil,
        templated: nil,
        properties: nil,
        height: nil,
        width: nil,
        children: nil
      )
      if item.mediaType.lowercased().hasPrefix("image/") {
        if isCover {
          images.insert(link, at: 0)
        } else {
          images.append(link)
        }
      } else {
        resources.append(link)
      }
    }

    let toc = parseTableOfContents(
      fileURL: fileURL,
      entries: entries,
      package: package,
      manifestById: manifestById
    )

    let title =
      LocalEpubXMLSupport.nonEmpty(package.title)
      ?? LocalEpubXMLSupport.cleanTitle(fallbackTitle)
    let progression = parseProgression(package.pageProgressionDirection)
    let webPubMetadata = WebPubMetadata(
      title: title,
      language: LocalEpubXMLSupport.nonEmpty(package.language),
      readingProgression: progression
    )
    let publication = WebPubPublication(
      metadata: webPubMetadata,
      readingOrder: readingOrder,
      resources: resources,
      toc: toc,
      images: images
    )

    let authors = package.creators.map { Author(name: $0, role: "author") }
    let readingDirection: String?
    switch progression {
    case .rtl: readingDirection = ReadingDirection.rtl.rawValue
    case .ltr: readingDirection = ReadingDirection.ltr.rawValue
    default: readingDirection = nil
    }

    let metadata = ExtractedLocalBookMetadata(
      title: title,
      seriesTitle: nil,
      number: nil,
      numberSort: nil,
      summary: LocalEpubXMLSupport.nonEmpty(package.summary),
      authors: authors,
      publisher: LocalEpubXMLSupport.nonEmpty(package.publisher),
      genres: package.subjects,
      tags: [],
      language: LocalEpubXMLSupport.nonEmpty(package.language),
      readingDirection: readingDirection,
      mediaType: "application/epub+zip",
      mediaProfile: .epub,
      pages: [],
      tableOfContents: [],
      webPubManifest: publication,
      coverArchiveEntry: coverPath
    )
    return ParsedEpub(metadata: metadata, webPubManifest: publication)
  }

  // MARK: - DRM

  private static func checkDRM(fileURL: URL, entries: [String: String]) throws {
    if entries["META-INF/rights.xml"] != nil || entries["META-INF/sinf.xml"] != nil {
      throw AppErrorType.operationFailed(
        message: "This EPUB is DRM-protected and cannot be imported.")
    }
    guard let encryptionPath = entries["META-INF/encryption.xml"],
      let data = try? ArchiveExtractionService.fileData(
        from: fileURL, entryPath: encryptionPath),
      let xml = String(data: data, encoding: .utf8)
    else { return }

    for match in xml.matches(of: /algorithm="([^"]+)"/) {
      let algorithm = String(match.1).lowercased()
      // IDPF / OEBPS font obfuscation is not DRM and is safe to ignore.
      if algorithm.contains("font-obfuscation") { continue }
      throw AppErrorType.operationFailed(
        message: "This EPUB is DRM-protected and cannot be imported.")
    }
  }

  // MARK: - TOC & Container

  private static func parseTableOfContents(
    fileURL: URL,
    entries: [String: String],
    package: LocalEpubOPFParser.Package,
    manifestById: [String: LocalEpubManifestItem]
  ) -> [WebPubLink] {
    if let ncxId = package.spineTocId, let ncxItem = manifestById[ncxId],
      let data = readEntry(fileURL: fileURL, entries: entries, path: ncxItem.decodedPath)
    {
      let baseDir = (ncxItem.decodedPath as NSString).deletingLastPathComponent
      let toc = LocalEpubNCXParser.parse(data: data, baseDir: baseDir)
      if !toc.isEmpty { return toc }
    }

    if let navItem = package.manifestItems.first(where: {
      $0.properties.split(separator: " ").contains("nav")
    }), let data = readEntry(fileURL: fileURL, entries: entries, path: navItem.decodedPath) {
      let baseDir = (navItem.decodedPath as NSString).deletingLastPathComponent
      return LocalEpubNavParser.parse(data: data, baseDir: baseDir)
    }
    return []
  }

  private static func parseContainerPath(from data: Data) -> String? {
    final class ContainerDelegate: NSObject, XMLParserDelegate {
      var fullPath: String?
      func parser(
        _ parser: XMLParser,
        didStartElement elementName: String,
        namespaceURI: String?,
        qualifiedName qName: String?,
        attributes attributeDict: [String: String] = [:]
      ) {
        if LocalEpubXMLSupport.localName(elementName) == "rootfile", fullPath == nil {
          fullPath = attributeDict["full-path"]
        }
      }
    }
    let delegate = ContainerDelegate()
    let parser = XMLParser(data: LocalEpubXMLSupport.sanitizeXMLData(data))
    parser.delegate = delegate
    guard parser.parse(), let path = delegate.fullPath else { return nil }
    return BookStorageLayout.normalizeArchivePath(path)
  }

  // MARK: - Helpers

  private static func findCoverPath(
    package: LocalEpubOPFParser.Package,
    manifestById: [String: LocalEpubManifestItem]
  ) -> String? {
    if let coverItem = package.manifestItems.first(where: {
      $0.properties.split(separator: " ").contains("cover-image")
    }) {
      return coverItem.decodedPath
    }
    if let coverId = package.coverMetaId, let item = manifestById[coverId] {
      return item.decodedPath
    }
    return package.manifestItems.first {
      $0.mediaType.lowercased().hasPrefix("image/")
        && $0.decodedPath.lowercased().contains("cover")
    }?.decodedPath
  }

  private static func readEntry(fileURL: URL, entries: [String: String], path: String) -> Data? {
    guard let original = entries[path] else { return nil }
    return try? ArchiveExtractionService.fileData(from: fileURL, entryPath: original)
  }

  private static func parseProgression(_ raw: String?) -> WebPubReadingProgression {
    switch raw?.lowercased() {
    case "rtl": return .rtl
    case "ltr": return .ltr
    case "ttb": return .ttb
    case "btt": return .btt
    default: return .auto
    }
  }
}
