nonisolated enum EpubResumeCandidate: Sendable {
  case remote(R2Progression)
  case mapped(R2Progression, from: ReadProgress)
  case missing
  case failed
}
