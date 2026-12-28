nonisolated enum EpubProgressionSyncResult: Sendable {
  case available(R2Progression)
  case superseded
  case missing
  case failed
}
