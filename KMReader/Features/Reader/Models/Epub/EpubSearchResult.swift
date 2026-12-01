import Foundation

nonisolated struct EpubSearchResult: Identifiable, Sendable {
  let chapterIndex: Int
  let chapterTitle: String
  let location: EpubTextLocation
  let before: String
  let match: String
  let after: String

  var id: String { "\(chapterIndex):\(location.offset)" }
}
