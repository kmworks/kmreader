nonisolated struct ReaderOpeningPosition: Sendable {
  let source: ReaderProgressSource
  let progress: ReadProgress?

  var isInProgress: Bool { progress != nil && progress?.completed != true }
  var resumePage: Int? { isInProgress ? progress?.page : nil }
}
