@MainActor
protocol ReaderProgressOwner: AnyObject {
  func flushProgress() -> Task<Void, Never>?
  func closeProgress()
}
