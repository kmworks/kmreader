import Foundation

nonisolated enum EpubProgressionOrigin: Sendable {
  case progress(Date?)
  case reader(ReaderProgressSource, fallback: Date?)
  case replay(PendingProgressSummary)
}
