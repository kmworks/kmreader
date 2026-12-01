import Foundation

/// Normalized text with UTF-16 source ranges retained for renderer geometry.
nonisolated struct EpubSearchText: Sendable {
  let text: String
  private let ranges: [NSRange]

  init(_ source: String, ignoringWhitespace: Bool = false) {
    var units: [UInt16] = []
    var ranges: [NSRange] = []
    var offset = 0
    for character in source {
      let original = String(character)
      let range = NSRange(location: offset, length: original.utf16.count)
      offset += range.length
      if character.isWhitespace {
        if !ignoringWhitespace, units.last != 32, !units.isEmpty {
          units.append(32)
          ranges.append(range)
        } else if !ignoringWhitespace, !ranges.isEmpty {
          ranges[ranges.count - 1].length = NSMaxRange(range) - ranges[ranges.count - 1].location
        }
        continue
      }
      let normalized = EpubSearchCaseFolding.fold(original.decomposedStringWithCanonicalMapping)
        .replacingOccurrences(of: "\u{00AD}", with: "")
      for unit in normalized.utf16 {
        units.append(unit)
        ranges.append(range)
      }
    }
    text = String(decoding: units, as: UTF16.self)
    self.ranges = ranges
  }

  func normalizedOffset(forSourceOffset offset: Int) -> Int {
    var low = 0
    var high = ranges.count
    while low < high {
      let mid = (low + high) / 2
      if ranges[mid].location < offset { low = mid + 1 } else { high = mid }
    }
    return low
  }

  func sourceRange(_ range: NSRange) -> NSRange? {
    guard range.length > 0, range.location >= 0, NSMaxRange(range) <= ranges.count else { return nil }
    let start = ranges[range.location].location
    return NSRange(location: start, length: NSMaxRange(ranges[NSMaxRange(range) - 1]) - start)
  }

  func matches(_ query: String, overlapping: Bool = false) -> [NSRange] {
    guard !query.isEmpty else { return [] }
    let source = text as NSString
    var remaining = NSRange(location: 0, length: source.length)
    var matches: [NSRange] = []
    while remaining.length > 0, !Task.isCancelled {
      let match = source.range(of: query, options: [], range: remaining)
      guard match.location != NSNotFound else { break }
      matches.append(match)
      let next = overlapping ? match.location + 1 : NSMaxRange(match)
      remaining = NSRange(location: next, length: source.length - next)
    }
    return matches
  }

  static func resolve(_ location: EpubTextLocation, in source: String) -> NSRange? {
    let normalized = EpubSearchText(source, ignoringWhitespace: true)
    let text = normalized.text as NSString
    let candidates = normalized.matches(location.quote, overlapping: true)
    let best = candidates.max { lhs, rhs in
      let left = contextScore(lhs, location: location, text: text)
      let right = contextScore(rhs, location: location, text: text)
      if left != right { return left < right }
      return abs(lhs.location - location.offset) > abs(rhs.location - location.offset)
    }
    return best.flatMap { normalized.sourceRange($0) }
  }

  private static func contextScore(_ range: NSRange, location: EpubTextLocation, text: NSString) -> Int {
    let prefix = Array(location.prefix.utf16)
    let suffix = Array(location.suffix.utf16)
    var score = 0
    for index in 0..<min(prefix.count, range.location) {
      guard text.character(at: range.location - index - 1) == prefix[prefix.count - index - 1] else { break }
      score += 1
    }
    for index in 0..<min(suffix.count, text.length - NSMaxRange(range)) {
      guard text.character(at: NSMaxRange(range) + index) == suffix[index] else { break }
      score += 1
    }
    return score
  }
}
