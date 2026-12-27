import Foundation

nonisolated enum ReadStatusTarget: Hashable, Sendable {
  case book(String)
  case series(String)

  func overlaps(_ other: Self) -> Bool {
    switch (self, other) {
    case (.book(let a), .book(let b)), (.series(let a), .series(let b)): a == b
    // A book's membership may not yet be cached.
    default: true
    }
  }
}
