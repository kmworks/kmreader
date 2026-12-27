import Foundation

nonisolated enum EpubProgressionOrigin: Sendable {
  case progress(ReadProgress)
  case reader(ReaderProgressSource, fallback: ReadProgress?)
  case replay(PendingProgressSummary)
}
