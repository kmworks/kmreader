import Foundation
import SwiftSoup

actor EpubSearchService {
  private var texts: [URL: String] = [:]

  private nonisolated static func decode(_ data: Data) throws -> String {
    let prefix = Array(data.prefix(4))
    let encoding: String.Encoding
    if prefix.starts(with: [0xFF, 0xFE]) || prefix.starts(with: [0xFE, 0xFF]) {
      encoding = .utf16
    } else if prefix.starts(with: [0, 0x3C]) {
      encoding = .utf16BigEndian
    } else if prefix.starts(with: [0x3C, 0]) {
      encoding = .utf16LittleEndian
    } else {
      encoding = .utf8
    }
    guard let text = String(data: data, encoding: encoding) else {
      throw CocoaError(.fileReadInapplicableStringEncoding)
    }
    return text
  }

  func search(_ chapter: EpubSearchChapter, query: String) throws -> [EpubSearchResult] {
    try Task.checkCancellation()
    let source: String
    if let cached = texts[chapter.url] {
      source = cached
    } else {
      let data = try Data(contentsOf: chapter.url)
      let document = try SwiftSoup.parse(Self.decode(data), chapter.url.absoluteString)
      try document.select("script, style, head, template, rt, rp, [hidden]").remove()
      source = try document.body()?.text() ?? ""
      texts[chapter.url] = source
    }
    let normalized = EpubSearchText(source)
    let compact = EpubSearchText(source, ignoringWhitespace: true)
    let needle = EpubSearchText(query.trimmingCharacters(in: .whitespacesAndNewlines)).text
    let nsSource = source as NSString
    return try normalized.matches(needle).compactMap { match in
      try Task.checkCancellation()
      guard let range = normalized.sourceRange(match), let swiftRange = Range(range, in: source) else { return nil }
      let prefix = String(source[..<swiftRange.lowerBound].suffix(60))
      let suffix = String(source[swiftRange.upperBound...].prefix(60))
      let quote = nsSource.substring(with: range)
      return EpubSearchResult(
        chapterIndex: chapter.index, chapterTitle: chapter.title,
        location: EpubTextLocation(
          quote: EpubSearchText(quote, ignoringWhitespace: true).text,
          prefix: String(EpubSearchText(prefix, ignoringWhitespace: true).text.suffix(32)),
          suffix: String(EpubSearchText(suffix, ignoringWhitespace: true).text.prefix(32)),
          offset: compact.normalizedOffset(forSourceOffset: range.location)
        ),
        before: String(prefix.suffix(30)), match: quote, after: String(suffix.prefix(30))
      )
    }
  }
}
