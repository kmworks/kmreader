#if os(macOS)
  import AppKit

  /// A discrete wheel event is a complete input. A phased gesture keeps its
  /// original action through the momentum events that follow finger lift.
  @MainActor
  struct ReaderWheelInput {
    private(set) var action: ReaderNavigationAction?

    mutating func receive(_ event: NSEvent) {
      if event.phase.contains(.began) || (event.phase.isEmpty && event.momentumPhase.isEmpty) {
        action = ReaderNavigationAction()
      }
    }
  }
#endif
