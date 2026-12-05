//
// LocalEpubNCXParser.swift
//
//

import Foundation

/// Parses an EPUB 2 NCX table of contents into WebPub TOC links.
nonisolated enum LocalEpubNCXParser {
  private struct Node {
    let title: String
    let href: String?
    let children: [Node]
  }

  static func parse(data: Data, baseDir: String) -> [WebPubLink] {
    let delegate = Delegate()
    let parser = XMLParser(data: LocalEpubXMLSupport.sanitizeXMLData(data))
    parser.delegate = delegate
    guard parser.parse(), !delegate.rootNodes.isEmpty else { return [] }
    return delegate.rootNodes.map { makeLink(from: $0, baseDir: baseDir) }
  }

  private static func makeLink(from node: Node, baseDir: String) -> WebPubLink {
    let resolved = node.href.flatMap {
      LocalEpubXMLSupport.resolveHref($0, relativeTo: baseDir, keepFragment: true)?.encodedHref
    }
    return WebPubLink(
      href: resolved,
      title: node.title,
      type: nil,
      rel: nil,
      templated: nil,
      properties: nil,
      height: nil,
      width: nil,
      children: node.children.isEmpty
        ? nil
        : node.children.map {
          makeLink(from: $0, baseDir: baseDir)
        }
    )
  }

  private final class Delegate: NSObject, XMLParserDelegate {
    var rootNodes: [Node] = []
    private var stack: [(label: String, href: String?, children: [Node])] = []
    private var currentText = ""
    private var inLabelText = false

    func parser(
      _ parser: XMLParser,
      didStartElement elementName: String,
      namespaceURI: String?,
      qualifiedName qName: String?,
      attributes attributeDict: [String: String] = [:]
    ) {
      switch LocalEpubXMLSupport.localName(elementName) {
      case "navPoint":
        stack.append((label: "", href: nil, children: []))
      case "text":
        inLabelText = true
        currentText = ""
      case "content":
        if !stack.isEmpty, let src = attributeDict["src"] {
          stack[stack.count - 1].href = src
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
      switch LocalEpubXMLSupport.localName(elementName) {
      case "text":
        if inLabelText, !stack.isEmpty {
          stack[stack.count - 1].label = currentText.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        inLabelText = false
      case "navPoint":
        guard let finished = stack.popLast() else { return }
        let fallback = String(localized: "Chapter")
        let node = Node(
          title: finished.label.isEmpty ? fallback : finished.label,
          href: finished.href,
          children: finished.children
        )
        if stack.isEmpty {
          rootNodes.append(node)
        } else {
          stack[stack.count - 1].children.append(node)
        }
      default:
        break
      }
    }
  }
}
