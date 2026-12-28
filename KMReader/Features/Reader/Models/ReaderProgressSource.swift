/// Immutable permission carried by a committed save, including across reader dismissal.
nonisolated final class ReaderProgressSource: Sendable {
  private let visit: ReaderProgressVisit
  private let revision: UInt64
  var instanceId: String { visit.instanceId }
  var bookId: String { visit.bookId }
  var isCurrent: Bool { revision == visit.revision }
  var isOpen: Bool { visit.accepts(revision) }

  init(visit: ReaderProgressVisit) {
    self.visit = visit
    revision = visit.revision
  }

  func close() { visit.close() }

  func accepting(_ action: ReaderNavigationAction) -> ReaderProgressSource? {
    let candidate = isCurrent ? self : ReaderProgressSource(visit: visit)
    guard candidate.revision <= action.revision, candidate.isOpen else { return nil }
    return candidate
  }
}
