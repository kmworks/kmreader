//
// LocalEpubNavParser.swift
//
//

import Foundation

/// Parses an EPUB 3 XHTML navigation document's `toc` nav into WebPub links.
nonisolated enum LocalEpubNavParser {
  private struct Node {
    var title: String
    var href: String?
    var children: [Node]
  }

  static func parse(data: Data, baseDir: String) -> [WebPubLink] {
    // Prefer `epub:type="toc"` (or `type="toc"` / `id="toc"`) over landmarks
    // or page-list navs; fall back to the first nav only if no toc nav exists.
    for requireTOC in [true, false] {
      let delegate = Delegate(baseDir: baseDir, requireTOC: requireTOC)
      let parser = XMLParser(data: LocalEpubXMLSupport.sanitizeXMLData(data))
      parser.delegate = delegate
      if parser.parse(), !delegate.rootNodes.isEmpty {
        return delegate.rootNodes.map { makeLink(from: $0) }
      }
    }
    return []
  }

  private static func makeLink(from node: Node) -> WebPubLink {
    WebPubLink(
      href: node.href,
      title: node.title,
      type: nil,
      rel: nil,
      templated: nil,
      properties: nil,
      height: nil,
      width: nil,
      children: node.children.isEmpty ? nil : node.children.map { makeLink(from: $0) }
    )
  }

  private final class Delegate: NSObject, XMLParserDelegate {
    var rootNodes: [Node] = []
    private let baseDir: String
    private let requireTOC: Bool
    private var navDepth = 0
    private var skippedNavDepth = 0
    private var listStack: [[Node]] = []
    private var openItems: [Node] = []
    private var currentText = ""
    private var inAnchor = false

    init(baseDir: String, requireTOC: Bool) {
      self.baseDir = baseDir
      self.requireTOC = requireTOC
    }

    func parser(
      _ parser: XMLParser,
      didStartElement elementName: String,
      namespaceURI: String?,
      qualifiedName qName: String?,
      attributes attributeDict: [String: String] = [:]
    ) {
      let name = LocalEpubXMLSupport.localName(elementName)
      switch name {
      case "nav":
        if navDepth > 0 {
          navDepth += 1
          return
        }
        if skippedNavDepth > 0 {
          skippedNavDepth += 1
          return
        }
        let typeAttr = attributeDict["epub:type"] ?? attributeDict["type"] ?? ""
        let isTOC =
          typeAttr.split(separator: " ").contains("toc")
          || attributeDict["id"]?.lowercased() == "toc"
        if requireTOC && !isTOC {
          skippedNavDepth = 1
          return
        }
        navDepth = 1
      case "ol" where navDepth > 0, "ul" where navDepth > 0:
        listStack.append([])
      case "li" where navDepth > 0:
        openItems.append(Node(title: "", href: nil, children: []))
      case "a" where navDepth > 0:
        inAnchor = true
        currentText = ""
        if !openItems.isEmpty, let href = attributeDict["href"] {
          openItems[openItems.count - 1].href =
            LocalEpubXMLSupport.resolveHref(href, relativeTo: baseDir, keepFragment: true)?
            .encodedHref
        }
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
      let name = LocalEpubXMLSupport.localName(elementName)
      switch name {
      case "nav":
        if navDepth > 0 {
          navDepth -= 1
        } else if skippedNavDepth > 0 {
          skippedNavDepth -= 1
        }
      case "a" where inAnchor:
        // Capture the anchor's own title at </a> so a parent <li> never
        // inherits the last nested child's title.
        if !openItems.isEmpty {
          let title = currentText.trimmingCharacters(in: .whitespacesAndNewlines)
          if !title.isEmpty {
            openItems[openItems.count - 1].title = title
          }
        }
        inAnchor = false
        currentText = ""
      case "li" where navDepth > 0:
        guard let finished = openItems.popLast() else { return }
        let fallback = String(localized: "Chapter")
        let node = Node(
          title: finished.title.isEmpty ? fallback : finished.title,
          href: finished.href,
          children: finished.children
        )
        if !openItems.isEmpty {
          openItems[openItems.count - 1].children.append(node)
        } else if !listStack.isEmpty {
          listStack[listStack.count - 1].append(node)
        }
      case "ol" where navDepth > 0, "ul" where navDepth > 0:
        if let finishedList = listStack.popLast(), !finishedList.isEmpty {
          if !openItems.isEmpty {
            openItems[openItems.count - 1].children.append(contentsOf: finishedList)
          } else if rootNodes.isEmpty {
            rootNodes = finishedList
          }
        }
      default:
        break
      }
    }
  }
}
