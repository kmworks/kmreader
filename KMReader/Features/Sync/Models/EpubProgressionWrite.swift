/// The evidence for a locator also determines which cached value it may replace.
nonisolated enum EpubProgressionWrite: Sendable {
  case position(bookId: String, progress: ReadProgress, locator: R2Progression, reader: ReaderProgressSource? = nil)
  case fill(DownloadedEpubProgression, R2Progression?)
  case reader(ReaderProgressSource, R2Progression)
  case replay(PendingProgressSummary, R2Progression?)

  var bookId: String {
    switch self {
    case .position(let id, _, _, _): id
    case .fill(let entry, _): entry.bookId
    case .reader(let source, _): source.bookId
    case .replay(let item, _): item.bookId
    }
  }

  var reader: ReaderProgressSource? {
    switch self {
    case .position(_, _, _, let source): source
    case .reader(let source, _): source
    case .fill, .replay: nil
    }
  }

  var locator: R2Progression? {
    switch self {
    case .position(_, _, let value, _), .reader(_, let value): value
    case .fill(_, let value), .replay(_, let value): value
    }
  }
}
