//
// LocalEpubOPFParser.swift
//
//

import Foundation

nonisolated struct LocalEpubManifestItem: Sendable {
  let id: String
  let decodedPath: String
  let encodedHref: String
  let mediaType: String
  let properties: String
}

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
    var package = Package()
    private let opfDir: String
    private var currentElement = ""
    private var currentText = ""
    private var collectionElementId: String?
    private var collectionMetaId: String?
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
        if attributeDict["name"] == "cover" {
          package.coverMetaId = attributeDict["content"]
        } else if attributeDict["name"] == "calibre:series" {
          package.seriesTitle = attributeDict["content"]
        } else if attributeDict["name"] == "calibre:series_index" {
          package.seriesIndex = attributeDict["content"].flatMap(Double.init)
        } else if attributeDict["property"] == "belongs-to-collection",
          let id = attributeDict["id"]
        {
          collectionElementId = id
          collectionMetaId = id
        } else if let refines = attributeDict["refines"], refines.hasPrefix("#"),
          let property = attributeDict["property"]
        {
          activeRefine = (String(refines.dropFirst()), property)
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
        if let idref = attributeDict["idref"], attributeDict["linear"] != "no" {
          package.spineIdrefs.append(idref)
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
        if let refine = activeRefine {
          activeRefine = nil
          if refine.id == collectionMetaId, refine.property == "group-position" {
            package.seriesIndex = Double(value)
          }
        } else if collectionElementId != nil {
          collectionElementId = nil
          if package.seriesTitle == nil {
            package.seriesTitle = value
          }
        }
      default:
        break
      }
    }
  }
}
