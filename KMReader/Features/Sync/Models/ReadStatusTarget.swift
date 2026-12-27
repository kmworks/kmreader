import Foundation

nonisolated enum ReadStatusTarget: Hashable, Sendable {
  case book(String)
  case series(String, bookIds: Set<String>)

  var bookIds: Set<String> {
    switch self {
    case .book(let id): [id]
    case .series(_, let ids): ids
    }
  }

  func overlaps(_ other: Self) -> Bool {
    if case .series(let a, _) = self, case .series(let b, _) = other, a == b { return true }
    return !bookIds.isDisjoint(with: other.bookIds)
  }
}
