import Foundation

nonisolated struct EpubTextLocation: Equatable, Sendable {
  let quote: String
  let prefix: String
  let suffix: String
  let offset: Int
}
