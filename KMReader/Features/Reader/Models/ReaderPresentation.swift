enum ReaderPresentation {
  case closed
  case active(ReaderSession)
  case dismissing(ReaderSession)

  var currentSession: ReaderSession? {
    guard case .active(let session) = self else { return nil }
    return session
  }

  var displayedSession: ReaderSession? {
    switch self {
    case .closed: nil
    case .active(let session), .dismissing(let session): session
    }
  }
}
