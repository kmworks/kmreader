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

  private struct ManifestItem: Sendable {
    let id: String
    let href: String
    let mediaType: String
    let properties: String
  }

  @concurrent
  static func parse(fileURL: URL, fallbackTitle: String) async throws -> ParsedEpub {
    let entries = try ArchiveExtractionService.regularArchivePaths(
      in: fileURL,
      normalizePath: BookStorageLayout.normalizeArchivePath
    )
    guard let containerOriginal = entries["META-INF/container.xml"],
      let containerData = try? ArchiveExtractionService.fileData(
        from: fileURL, entryPath: containerOriginal),
      let opfEntryPath = parseContainerPath(from: containerData),
      let opfOriginal = entries[opfEntryPath] ?? entries[opfEntryPath.lowercased()],
      let opfData = try? ArchiveExtractionService.fileData(from: fileURL, entryPath: opfOriginal)
    else {
      throw AppErrorType.dataCorrupted(message: "Invalid EPUB package (missing OPF).")
    }

    let opfDir = (opfEntryPath as NSString).deletingLastPathComponent
    let delegate = OPFDelegate(opfDir: opfDir)
    let parser = XMLParser(data: opfData)
    parser.delegate = delegate
    guard parser.parse(), !delegate.spineIdrefs.isEmpty else {
      throw AppErrorType.dataCorrupted(message: "Unable to read EPUB spine.")
    }

    let manifestById = Dictionary(
      delegate.manifestItems.map { ($0.id, $0) },
      uniquingKeysWith: { first, _ in first }
    )

    var readingOrder: [WebPubLink] = []
    for idref in delegate.spineIdrefs {
      guard let item = manifestById[idref] else { continue }
      readingOrder.append(
        WebPubLink(
          href: item.href,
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

    let spineHrefs = Set(readingOrder.compactMap(\.href))
    let coverEntry = findCoverEntry(delegate: delegate, manifestById: manifestById)
    var resources: [WebPubLink] = []
    var images: [WebPubLink] = []
    for item in delegate.manifestItems where !spineHrefs.contains(item.href) {
      let isCover = item.href == coverEntry
      let link = WebPubLink(
        href: item.href,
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
      delegate: delegate,
      manifestById: manifestById
    )

    let title = nonEmpty(delegate.title) ?? cleanTitle(fallbackTitle)
    let progression = parseProgression(delegate.pageProgressionDirection)
    let webPubMetadata = WebPubMetadata(
      title: title,
      language: nonEmpty(delegate.language),
      readingProgression: progression
    )
    let publication = WebPubPublication(
      metadata: webPubMetadata,
      readingOrder: readingOrder,
      resources: resources,
      toc: toc,
      images: images
    )

    let authors = delegate.creators.map { Author(name: $0, role: "author") }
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
      summary: nonEmpty(delegate.summary),
      authors: authors,
      publisher: nonEmpty(delegate.publisher),
      genres: delegate.subjects,
      tags: [],
      language: nonEmpty(delegate.language),
      readingDirection: readingDirection,
      mediaType: "application/epub+zip",
      mediaProfile: .epub,
      pages: [],
      tableOfContents: [],
      webPubManifest: publication,
      coverArchiveEntry: coverEntry
    )
    return ParsedEpub(metadata: metadata, webPubManifest: publication)
  }

  // MARK: - TOC

  private static func parseTableOfContents(
    fileURL: URL,
    entries: [String: String],
    delegate: OPFDelegate,
    manifestById: [String: ManifestItem]
  ) -> [WebPubLink] {
    if let ncxId = delegate.spineTocId, let ncxItem = manifestById[ncxId],
      let data = readEntry(fileURL: fileURL, entries: entries, path: ncxItem.href)
    {
      let ncxDelegate = NCXDelegate()
      let parser = XMLParser(data: data)
      parser.delegate = ncxDelegate
      if parser.parse(), !ncxDelegate.rootPoints.isEmpty {
        let baseDir = (ncxItem.href as NSString).deletingLastPathComponent
        return ncxDelegate.rootPoints.map { makeWebPubTOCLink(from: $0, baseDir: baseDir) }
      }
    }

    if let navItem = delegate.manifestItems.first(where: {
      $0.properties.split(separator: " ").contains("nav")
    }), let data = readEntry(fileURL: fileURL, entries: entries, path: navItem.href) {
      let navDelegate = NavXHTMLDelegate()
      let parser = XMLParser(data: data)
      parser.delegate = navDelegate
      if parser.parse(), !navDelegate.rootItems.isEmpty {
        let baseDir = (navItem.href as NSString).deletingLastPathComponent
        return navDelegate.rootItems.map { makeWebPubTOCLink(from: $0, baseDir: baseDir) }
      }
    }
    return []
  }

  private struct TOCNode {
    let title: String
    let href: String?
    let children: [TOCNode]
  }

  private static func makeWebPubTOCLink(from node: TOCNode, baseDir: String) -> WebPubLink {
    let resolvedHref = node.href.flatMap { resolveHref($0, relativeTo: baseDir, keepFragment: true) }
    let children =
      node.children.isEmpty
      ? nil
      : node.children.map {
        makeWebPubTOCLink(from: $0, baseDir: baseDir)
      }
    return WebPubLink(
      href: resolvedHref,
      title: node.title,
      type: nil,
      rel: nil,
      templated: nil,
      properties: nil,
      height: nil,
      width: nil,
      children: children
    )
  }

  private final class NCXDelegate: NSObject, XMLParserDelegate {
    var rootPoints: [TOCNode] = []
    private var stack: [(label: String, href: String?, children: [TOCNode])] = []
    private var currentText = ""
    private var inLabelText = false
    private var inContentSrc = false

    func parser(
      _ parser: XMLParser,
      didStartElement elementName: String,
      namespaceURI: String?,
      qualifiedName qName: String?,
      attributes attributeDict: [String: String] = [:]
    ) {
      let name = elementName.components(separatedBy: ":").last ?? elementName
      switch name {
      case "navPoint":
        stack.append((label: "", href: nil, children: []))
      case "text":
        inLabelText = true
        currentText = ""
      case "content":
        if !stack.isEmpty, attributeDict["src"] != nil {
          stack[stack.count - 1].href = attributeDict["src"]
        }
      default:
        break
      }
    }

    func parser(_ parser: XMLParser, foundCharacters string: String) {
      if inLabelText {
        currentText += string
      }
    }

    func parser(
      _ parser: XMLParser,
      didEndElement elementName: String,
      namespaceURI: String?,
      qualifiedName qName: String?
    ) {
      let name = elementName.components(separatedBy: ":").last ?? elementName
      switch name {
      case "text":
        if inLabelText, !stack.isEmpty {
          stack[stack.count - 1].label = currentText.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        inLabelText = false
      case "navPoint":
        guard let finished = stack.popLast() else { return }
        let node = TOCNode(
          title: finished.label.isEmpty ? "Chapter" : finished.label,
          href: finished.href,
          children: finished.children
        )
        if stack.isEmpty {
          rootPoints.append(node)
        } else {
          stack[stack.count - 1].children.append(node)
        }
      default:
        break
      }
    }
  }

  private final class NavXHTMLDelegate: NSObject, XMLParserDelegate {
    var rootItems: [TOCNode] = []
    private var navDepth = 0
    private var listStack: [[TOCNode]] = []
    private var openItems: [(href: String?, children: [TOCNode])] = []
    private var currentHref: String?
    private var currentText = ""
    private var inAnchor = false
    private var navFound = false

    func parser(
      _ parser: XMLParser,
      didStartElement elementName: String,
      namespaceURI: String?,
      qualifiedName qName: String?,
      attributes attributeDict: [String: String] = [:]
    ) {
      let name = elementName.components(separatedBy: ":").last ?? elementName
      switch name {
      case "nav":
        if !navFound {
          navFound = true
          navDepth = 1
        } else if navDepth > 0 {
          navDepth += 1
        }
      case "ol",
        "ul" where navDepth > 0:
        listStack.append([])
      case "li" where navDepth > 0:
        openItems.append((href: nil, children: []))
      case "a" where navDepth > 0:
        inAnchor = true
        currentHref = attributeDict["href"]
        currentText = ""
      default:
        break
      }
    }

    func parser(_ parser: XMLParser, foundCharacters string: String) {
      if inAnchor {
        currentText += string
      }
    }

    func parser(
      _ parser: XMLParser,
      didEndElement elementName: String,
      namespaceURI: String?,
      qualifiedName qName: String?
    ) {
      let name = elementName.components(separatedBy: ":").last ?? elementName
      switch name {
      case "nav" where navDepth > 0:
        navDepth -= 1
      case "a" where inAnchor:
        if !openItems.isEmpty {
          openItems[openItems.count - 1].href = currentHref
        }
        inAnchor = false
      case "li" where navDepth > 0:
        guard let finished = openItems.popLast() else { return }
        let title = currentText.trimmingCharacters(in: .whitespacesAndNewlines)
        let node = TOCNode(
          title: title.isEmpty ? "Section" : title,
          href: finished.href,
          children: finished.children
        )
        if !openItems.isEmpty {
          openItems[openItems.count - 1].children.append(node)
        } else if !listStack.isEmpty {
          listStack[listStack.count - 1].append(node)
        }
      case "ol",
        "ul" where navDepth > 0:
        if let finishedList = listStack.popLast(), !finishedList.isEmpty {
          if !openItems.isEmpty {
            openItems[openItems.count - 1].children.append(contentsOf: finishedList)
          } else if rootItems.isEmpty {
            rootItems = finishedList
          }
        }
      default:
        break
      }
    }
  }

  // MARK: - OPF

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
        if elementName == "rootfile", fullPath == nil {
          fullPath = attributeDict["full-path"]
        }
      }
    }
    let delegate = ContainerDelegate()
    let parser = XMLParser(data: data)
    parser.delegate = delegate
    guard parser.parse(), let path = delegate.fullPath else { return nil }
    return BookStorageLayout.normalizeArchivePath(path)
  }

  private final class OPFDelegate: NSObject, XMLParserDelegate {
    var title = ""
    var language = ""
    var summary = ""
    var publisher = ""
    var creators: [String] = []
    var subjects: [String] = []
    var coverMetaId: String?
    var manifestItems: [ManifestItem] = []
    var spineIdrefs: [String] = []
    var spineTocId: String?
    var pageProgressionDirection: String?

    private let opfDir: String
    private var currentElement = ""
    private var currentText = ""

    init(opfDir: String) {
      self.opfDir = opfDir
    }

    func parser(
      _ parser: XMLParser,
      didStartElement elementName: String,
      namespaceURI: String?,
      qualifiedName qName: String?,
      attributes attributeDict: [String: String] = [:]
    ) {
      let name = elementName.components(separatedBy: ":").last ?? elementName
      currentElement = name
      currentText = ""
      switch name {
      case "meta":
        if attributeDict["name"] == "cover" {
          coverMetaId = attributeDict["content"]
        }
      case "item":
        if let id = attributeDict["id"], let rawHref = attributeDict["href"],
          let resolvedHref = resolveHref(rawHref, relativeTo: opfDir, keepFragment: false)
        {
          manifestItems.append(
            ManifestItem(
              id: id,
              href: resolvedHref,
              mediaType: attributeDict["media-type"] ?? "application/xhtml+xml",
              properties: attributeDict["properties"] ?? ""
            )
          )
        }
      case "spine":
        spineTocId = attributeDict["toc"]
        pageProgressionDirection = attributeDict["page-progression-direction"]
      case "itemref":
        if let idref = attributeDict["idref"], attributeDict["linear"] != "no" {
          spineIdrefs.append(idref)
        }
      default:
        break
      }
    }

    func parser(_ parser: XMLParser, foundCharacters string: String) {
      currentText += string
    }

    func parser(
      _ parser: XMLParser,
      didEndElement elementName: String,
      namespaceURI: String?,
      qualifiedName qName: String?
    ) {
      let value = currentText.trimmingCharacters(in: .whitespacesAndNewlines)
      guard !value.isEmpty else { return }
      switch currentElement {
      case "title" where title.isEmpty: title = value
      case "language" where language.isEmpty: language = value
      case "description" where summary.isEmpty: summary = value
      case "publisher" where publisher.isEmpty: publisher = value
      case "creator": creators.append(value)
      case "subject": subjects.append(value)
      default: break
      }
    }
  }

  // MARK: - Helpers

  private static func findCoverEntry(
    delegate: OPFDelegate,
    manifestById: [String: ManifestItem]
  ) -> String? {
    if let coverItem = delegate.manifestItems.first(where: {
      $0.properties.split(separator: " ").contains("cover-image")
    }) {
      return coverItem.href
    }
    if let coverId = delegate.coverMetaId, let item = manifestById[coverId] {
      return item.href
    }
    return delegate.manifestItems.first {
      $0.mediaType.lowercased().hasPrefix("image/")
        && $0.href.lowercased().contains("cover")
    }?.href
  }

  private static func readEntry(fileURL: URL, entries: [String: String], path: String) -> Data? {
    guard let original = entries[path] ?? entries[path.lowercased()] else { return nil }
    return try? ArchiveExtractionService.fileData(from: fileURL, entryPath: original)
  }

  /// Resolves an OPF/NCX/Nav-relative href against its base directory,
  /// normalizing `.` and `..` segments lexically.
  static func resolveHref(_ href: String, relativeTo baseDir: String, keepFragment: Bool) -> String? {
    let trimmed = href.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty else { return nil }
    if trimmed.hasPrefix("http://") || trimmed.hasPrefix("https://") {
      return nil
    }

    let fragment: String
    if let hashIndex = trimmed.firstIndex(of: "#") {
      fragment = keepFragment ? String(trimmed[hashIndex...]) : ""
    } else {
      fragment = ""
    }
    let pathPart = trimmed.split(separator: "#", maxSplits: 1).first.map(String.init) ?? trimmed
    let decoded = pathPart.removingPercentEncoding ?? pathPart
    let combined = baseDir.isEmpty ? decoded : "\(baseDir)/\(decoded)"

    var segments: [String] = []
    for segment in combined.split(separator: "/", omittingEmptySubsequences: true) {
      if segment == "." { continue }
      if segment == ".." {
        if !segments.isEmpty { segments.removeLast() }
      } else {
        segments.append(String(segment))
      }
    }
    let normalized = segments.joined(separator: "/")
    return normalized.isEmpty ? nil : normalized + fragment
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

  private static func nonEmpty(_ value: String?) -> String? {
    guard let trimmed = value?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty
    else { return nil }
    return trimmed
  }

  private static func cleanTitle(_ fileName: String) -> String {
    let base = (fileName as NSString).deletingPathExtension
    let cleaned = base.replacingOccurrences(of: "_", with: " ")
      .trimmingCharacters(in: .whitespacesAndNewlines)
    return cleaned.isEmpty ? fileName : cleaned
  }
}
