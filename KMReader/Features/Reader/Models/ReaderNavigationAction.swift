import Foundation

/// Capture at input, before any animation, layout or asynchronous resource load.
nonisolated struct ReaderNavigationAction: Sendable, Equatable {
  let id = UUID()
  let revision = ReaderProgressVisit.currentRevision
}
