import Foundation

nonisolated enum EpubContentAnchor: Equatable, Sendable {
  case fragment(String)
  case text(EpubTextLocation)
}
