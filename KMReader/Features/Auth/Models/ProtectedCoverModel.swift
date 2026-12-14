//
// ProtectedCoverModel.swift
//

#if os(iOS)
  import Observation

  /// State shared with the cover, which lives in its own window.
  @MainActor
  @Observable
  final class ProtectedCoverModel {
    var showsProgress = false
    var requestedAction: ProtectedCoverAction?
  }
#endif
