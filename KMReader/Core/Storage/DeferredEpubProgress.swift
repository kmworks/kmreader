/// Only consecutive held writes from the same open reader can stand in for
/// the progress it saw on opening. The durable position outlives this owner.
nonisolated struct DeferredEpubProgress: Sendable {
  private(set) weak var source: ReaderProgressSource?
  private let base: ReadProgress?
  private let current: ReadProgress?

  init(
    source: ReaderProgressSource, replacing previous: ReadProgress?, with current: ReadProgress?,
    pending: DeferredEpubProgress?
  ) {
    self.source = source
    self.current = current
    if let pending, pending.source === source, pending.current == previous {
      base = pending.base
    } else {
      base = previous
    }
  }

  func continues(_ progress: ReadProgress?, for reader: ReaderProgressSource, stored: ReadProgress?) -> Bool {
    source === reader && base == progress && current == stored
  }
}
