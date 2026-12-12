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

  /// Collection names from `<SeriesGroup>` (Komga's mapping) and `<Collections>`.
  static func collections(from values: [String: String]) -> [String] {
    splitNames([values["SeriesGroup"], values["Collections"]])
  }

  /// Read lists matching Komga's `ComicInfoProvider` (`<AlternateSeries>` with
  /// `<AlternateNumber>`, `<StoryArc>` zipped with `<StoryArcNumber>`), plus
  /// `<ReadLists>` written by ComicInfo v2.1 tools.
  static func readLists(from values: [String: String]) -> [LocalComicInfoReadListEntry] {
    var entries: [LocalComicInfoReadListEntry] = []
    if let alternateSeries = nonEmpty(values["AlternateSeries"]) {
      let number = values["AlternateNumber"].flatMap { Int($0.trimmingCharacters(in: .whitespaces)) }
      entries.append(LocalComicInfoReadListEntry(name: alternateSeries, number: number))
    }

    if let storyArc = nonEmpty(values["StoryArc"]) {
      let arcs = storyArc.split(separator: ",").map {
        $0.trimmingCharacters(in: .whitespacesAndNewlines)
      }
      let numbers =
        values["StoryArcNumber"]?.split(separator: ",").map {
          Int($0.trimmingCharacters(in: .whitespaces))
        } ?? []
      if !numbers.isEmpty {
        for (arc, number) in zip(arcs, numbers) where !arc.isEmpty && number != nil {
          entries.append(LocalComicInfoReadListEntry(name: arc, number: number))
        }
      } else {
        for arc in arcs where !arc.isEmpty {
          entries.append(LocalComicInfoReadListEntry(name: arc, number: nil))
        }
      }
    }

    for name in splitNames([values["ReadLists"]]) {
      entries.append(LocalComicInfoReadListEntry(name: name, number: nil))
    }

    var seen = Set<String>()
    return entries.filter { seen.insert($0.name.lowercased()).inserted }
  }

  private static func splitNames(_ rawValues: [String?]) -> [String] {
    var seen = Set<String>()
    var names: [String] = []
    for raw in rawValues.compactMap({ $0 }) {
      for part in raw.split(separator: ",") {
        let name = part.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty, seen.insert(name.lowercased()).inserted else { continue }
        names.append(name)
      }
    }
    return names
  }

  private static func nonEmpty(_ value: String?) -> String? {
    guard let trimmed = value?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty
    else { return nil }
    return trimmed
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
      values[currentElement, default: ""] += string
    }

    func parser(
      _ parser: XMLParser,
      didEndElement elementName: String,
      namespaceURI: String?,
      qualifiedName qName: String?
    ) {
      if currentElement == elementName {
        values[elementName] = values[elementName]?.trimmingCharacters(in: .whitespacesAndNewlines)
        currentElement = ""
      }
    }
  }
}
