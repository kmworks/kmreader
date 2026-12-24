//
// LocalEpubOPFParser.swift
//
//

import Foundation

/// Parses an EPUB OPF package document (metadata, manifest, spine).
nonisolated enum LocalEpubOPFParser {
  struct Package: Sendable {
    var title = ""
    var language = ""
    var summary = ""
    var publisher = ""
    var creators: [String] = []
    var subjects: [String] = []
    var coverMetaId: String?
    var manifestItems: [LocalEpubManifestItem] = []
    var spineIdrefs: [String] = []
    /// Every spine `itemref` in document order, including `linear="no"` pages.
    /// Komga's Divina EPUB detection evaluates all spine itemrefs.
    var allSpineIdrefs: [String] = []
    var spineTocId: String?
    var pageProgressionDirection: String?
    var seriesTitle: String?
    var seriesIndex: Double?
  }

  static func parse(data: Data, opfDir: String) throws -> Package {
    let delegate = Delegate(opfDir: opfDir)
    let parser = XMLParser(data: LocalEpubXMLSupport.sanitizeXMLData(data))
    parser.delegate = delegate
    guard parser.parse(), !delegate.package.spineIdrefs.isEmpty else {
      throw AppErrorType.dataCorrupted(message: "Unable to read EPUB spine.")
    }
    return delegate.package
  }

  private final class Delegate: NSObject, XMLParserDelegate {
    private struct CollectionInfo {
      var title: String?
      var type: String?
      var position: Double?
    }

    var package = Package()
    private let opfDir: String
    private var currentElement = ""
    private var currentText = ""
    private var collections: [String: CollectionInfo] = [:]
    private var collectionOrder: [String] = []
    private var activeCollectionId: String?
    private var activeRefine: (id: String, property: String)?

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
      let name = LocalEpubXMLSupport.localName(elementName)
      currentElement = name
      currentText = ""
      switch name {
      case "meta":
        activeCollectionId = nil
        activeRefine = nil
        if attributeDict["name"] == "cover" {
          package.coverMetaId = attributeDict["content"]
        } else if attributeDict["name"] == "calibre:series" {
          package.seriesTitle = LocalEpubXMLSupport.nonEmpty(attributeDict["content"] ?? "")
        } else if attributeDict["name"] == "calibre:series_index",
          let raw = attributeDict["content"].flatMap(Double.init), raw.isFinite
        {
          package.seriesIndex = raw
        } else if let property = attributeDict["property"] {
          if property == "belongs-to-collection" {
            let id = attributeDict["id"] ?? "__collection_\(collectionOrder.count)"
            activeCollectionId = id
            if collections[id] == nil {
              collections[id] = CollectionInfo()
              collectionOrder.append(id)
            }
          } else if let refines = attributeDict["refines"], refines.hasPrefix("#") {
            activeRefine = (String(refines.dropFirst()), property)
          }
        }
      case "item":
        if let id = attributeDict["id"], let rawHref = attributeDict["href"],
          let resolved = LocalEpubXMLSupport.resolveHref(
            rawHref, relativeTo: opfDir, keepFragment: false)
        {
          package.manifestItems.append(
            LocalEpubManifestItem(
              id: id,
              decodedPath: resolved.decodedPath,
              encodedHref: resolved.encodedHref,
              mediaType: attributeDict["media-type"] ?? "application/xhtml+xml",
              properties: attributeDict["properties"] ?? ""
            )
          )
        }
      case "spine":
        package.spineTocId = attributeDict["toc"]
        package.pageProgressionDirection = attributeDict["page-progression-direction"]
      case "itemref":
        if let idref = attributeDict["idref"] {
          package.allSpineIdrefs.append(idref)
          if attributeDict["linear"] != "no" {
            package.spineIdrefs.append(idref)
          }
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
      let name = LocalEpubXMLSupport.localName(elementName)
      let endedCollectionId = activeCollectionId
      let endedRefine = activeRefine
      if name == "meta" {
        activeCollectionId = nil
        activeRefine = nil
      }
      defer {
        if name == currentElement {
          currentElement = ""
          currentText = ""
        }
      }
      guard name == currentElement,
        let value = LocalEpubXMLSupport.nonEmpty(currentText)
      else { return }

      switch name {
      case "title" where package.title.isEmpty:
        package.title = value
      case "language" where package.language.isEmpty:
        package.language = value
      case "description" where package.summary.isEmpty:
        package.summary = value
      case "publisher" where package.publisher.isEmpty:
        package.publisher = value
      case "creator" where !package.creators.contains(value):
        package.creators.append(value)
      case "subject" where !package.subjects.contains(value):
        package.subjects.append(value)
      case "meta":
        if let refine = endedRefine {
          var info = collections[refine.id] ?? CollectionInfo()
          if collections[refine.id] == nil {
            collectionOrder.append(refine.id)
          }
          switch refine.property {
          case "collection-type":
            info.type = value.lowercased()
          case "group-position":
            if let position = Double(value), position.isFinite {
              info.position = position
            }
          default:
            break
          }
          collections[refine.id] = info
        } else if let id = endedCollectionId {
          collections[id]?.title = value
        }
      default:
        break
      }
    }

    func parserDidEndDocument(_ parser: XMLParser) {
      // Keep Calibre's series title + index paired when present; otherwise
      // pick the first EPUB 3 collection explicitly typed as `series` (or
      // untyped), ignoring award/reading-list `set` collections.
      if package.seriesTitle != nil {
        return
      }
      let candidates = collectionOrder.compactMap { id -> CollectionInfo? in
        guard let info = collections[id], info.title != nil else { return nil }
        return info.type == nil || info.type == "series" ? info : nil
      }
      let chosen = candidates.first(where: { $0.type == "series" }) ?? candidates.first
      if let chosen {
        package.seriesTitle = chosen.title
        // Without a Calibre series title, any Calibre index is an orphan (Calibre
        // writes 1 for standalone books) and must not override the EPUB 3 position.
        package.seriesIndex = chosen.position
      }
    }
  }
}
