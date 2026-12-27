import Foundation

nonisolated enum ReadStatusTarget: Sendable {
  case book(String)
  case series(String, bookIds: Set<String>)

  var bookIds: Set<String> {
    switch self {
    case .book(let id): [id]
    case .series(_, let ids): ids
    }
  }
}
