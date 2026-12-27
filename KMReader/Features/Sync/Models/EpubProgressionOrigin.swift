import Foundation

nonisolated enum EpubProgressionOrigin: Sendable {
  case progress(Date?)
  case reader(ReaderProgressSource, fallback: ReadProgress?)
  case replay(PendingProgressSummary)
}
