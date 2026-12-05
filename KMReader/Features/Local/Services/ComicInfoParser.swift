//
// ComicInfoParser.swift
//
//

import Foundation

/// Minimal `ComicInfo.xml` reader for local CBZ/CBR imports.
nonisolated enum ComicInfoParser {
  static func parse(data: Data) -> [String: String] {
    let delegate = Delegate()
    let parser = XMLParser(data: data)
    parser.delegate = delegate
    parser.parse()
    return delegate.values
  }

  private final class Delegate: NSObject, XMLParserDelegate {
    var currentElement = ""
    var values: [String: String] = [:]

    func parser(
      _ parser: XMLParser,
      didStartElement elementName: String,
      namespaceURI: String?,
      qualifiedName qName: String?,
      attributes attributeDict: [String: String] = [:]
    ) {
      currentElement = elementName
    }

    func parser(_ parser: XMLParser, foundCharacters string: String) {
      let trimmed = string.trimmingCharacters(in: .whitespacesAndNewlines)
      guard !trimmed.isEmpty else { return }
      values[currentElement, default: ""] += trimmed
    }

    func parser(
      _ parser: XMLParser,
      didEndElement elementName: String,
      namespaceURI: String?,
      qualifiedName qName: String?
    ) {
      if currentElement == elementName {
        currentElement = ""
      }
    }
  }
}
