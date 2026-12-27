nonisolated enum EpubResumeCandidate: Sendable {
  case remote(R2Progression)
  case mapped(R2Progression, from: ReadProgress)

  var locator: R2Progression {
    switch self {
    case .remote(let locator), .mapped(let locator, _): locator
    }
  }
}
