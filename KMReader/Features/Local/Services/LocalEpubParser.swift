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

    let spinePaths = Set(package.spineIdrefs.compactMap { manifestById[$0]?.decodedPath })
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

    let divinaPages = LocalEpubDivinaAnalyzer.detectPages(
      fileURL: fileURL,
      entries: entries,
      package: package,
      manifestById: manifestById
    )

    // Calibre writes an index of 1 for books without a series.
    let seriesIndex = package.seriesTitle == nil ? nil : package.seriesIndex
    let seriesNumber: String?
    if let seriesIndex, seriesIndex.isFinite {
      if let intValue = Int(exactly: seriesIndex) {
        seriesNumber = String(intValue)
      } else {
        seriesNumber = String(seriesIndex)
      }
    } else {
      seriesNumber = nil
    }
    let finiteSeriesIndex = seriesIndex.flatMap { $0.isFinite ? $0 : nil }

    let metadata = ExtractedLocalBookMetadata(
      title: title,
      seriesTitle: LocalEpubXMLSupport.nonEmpty(package.seriesTitle),
      number: seriesNumber,
      numberSort: finiteSeriesIndex,
      summary: LocalEpubXMLSupport.nonEmpty(package.summary),
      authors: authors,
      publisher: LocalEpubXMLSupport.nonEmpty(package.publisher),
      genres: package.subjects,
      tags: [],
      language: LocalEpubXMLSupport.nonEmpty(package.language),
      readingDirection: readingDirection,
      mediaType: "application/epub+zip",
      mediaProfile: .epub,
      pages: divinaPages,
      tableOfContents: [],
      webPubManifest: publication,
      coverArchiveEntry: coverPath,
      epubDivinaCompatible: !divinaPages.isEmpty,
      seriesGroupingTitle: LocalEpubXMLSupport.nonEmpty(package.seriesTitle)
    )
    return ParsedEpub(metadata: metadata, webPubManifest: publication)
  }

  // MARK: - DRM

  private static let allowedFontObfuscationAlgorithms: Set<String> = [
    "http://www.idpf.org/2008/embedding",
    "http://ns.adobe.com/pdf/enc#rc",
    "http://www.idpf.org/2008/oebps-font-obfuscation",
  ]

  private static func checkDRM(fileURL: URL, entries: [String: String]) throws {
    let drmError = AppErrorType.operationFailed(
      message: String(localized: "This EPUB is DRM-protected and cannot be imported."))
    if entries["META-INF/rights.xml"] != nil
      || entries["META-INF/sinf.xml"] != nil
      || entries["META-INF/license.lcpl"] != nil
    {
      throw drmError
    }
    guard let encryptionPath = entries["META-INF/encryption.xml"] else { return }
    // Fail closed if an encryption descriptor exists but cannot be read or parsed.
    guard
      let data = try? ArchiveExtractionService.fileData(
        from: fileURL, entryPath: encryptionPath)
    else { throw drmError }

    let delegate = EncryptionDelegate()
    let parser = XMLParser(data: LocalEpubXMLSupport.sanitizeXMLData(data))
    parser.delegate = delegate
    guard parser.parse() else { throw drmError }
    for algorithm in delegate.algorithms {
      if !allowedFontObfuscationAlgorithms.contains(algorithm.lowercased()) {
        throw drmError
      }
    }
  }

  private final class EncryptionDelegate: NSObject, XMLParserDelegate {
    var algorithms: [String] = []

    func parser(
      _ parser: XMLParser,
      didStartElement elementName: String,
      namespaceURI: String?,
      qualifiedName qName: String?,
      attributes attributeDict: [String: String] = [:]
    ) {
      guard LocalEpubXMLSupport.localName(elementName).lowercased() == "encryptionmethod" else {
        return
      }
      for (key, value) in attributeDict where key.lowercased() == "algorithm" {
        algorithms.append(value)
      }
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
    if let coverItem = package.manifestItems.first(where: { $0.id == "cover-image" }) {
      return coverItem.decodedPath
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
