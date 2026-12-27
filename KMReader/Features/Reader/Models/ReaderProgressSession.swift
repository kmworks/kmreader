import Foundation
import Observation

/// One book in one reader. Only a reading action can start a new recording
/// interval. Saves already in flight keep their original source.
@MainActor
@Observable
final class ReaderProgressSession<Position> {
  private(set) var source: ReaderProgressSource
  @ObservationIgnored private var gate: ReaderProgressRecordingGate
  @ObservationIgnored private(set) var start: Position?
  @ObservationIgnored private var enteredBackwards = false
  @ObservationIgnored private(set) var pendingSave: Task<Void, Never>?

  init(source: ReaderProgressSource, wasInProgress: Bool) {
    self.source = source
    gate = ReaderProgressRecordingGate(wasInProgress: wasInProgress)
  }

  func establishStart(_ position: Position) {
    if start == nil { start = position }
  }

  @discardableResult
  func beginNavigation(from position: Position) -> Bool {
    guard !source.isCurrent else {
      establishStart(position)
      return false
    }
    source = ReaderProgressSource(instanceId: source.instanceId, bookId: source.bookId)
    gate = ReaderProgressRecordingGate(wasInProgress: false)
    start = position
    enteredBackwards = false
    return true
  }

  func admit(distance: Int, completed: Bool, pageCount: Int?) -> Bool {
    guard source.isCurrent,
      gate.allowsRecording(distance: distance, completed: completed, pageCount: pageCount)
    else { return false }
    gate.markRecorded()
    return true
  }

  func choose(_ position: Position) {
    guard source.isCurrent else { return }
    start = position
    gate.markRecorded()
  }

  func enqueue(_ save: @escaping @MainActor (ReaderProgressSource) async -> Void) {
    guard source.isCurrent else { return }
    pendingSave = Task { [pendingSave, source] in
      await pendingSave?.value
      await save(source)
    }
  }
}

extension ReaderProgressSession where Position == Int {
  func navigate(
    to page: Int, from previous: Int?, enteringBackwards: Bool = false,
    finalPage: Int, pageCount: Int, onCompletion: (@MainActor () -> Void)? = nil
  ) {
    beginNavigation(from: previous ?? page)
    if previous == nil {
      if enteringBackwards || enteredBackwards {
        start = page
        gate = ReaderProgressRecordingGate(wasInProgress: false)
      }
      enteredBackwards = enteringBackwards
    }
    let completed = page >= finalPage
    let baseline = start ?? page
    if enteredBackwards {
      guard gate.allowsRecording(page: page, landingPage: baseline, finalPage: finalPage) else { return }
      gate.markRecorded()
    } else {
      guard admit(distance: abs(page - baseline), completed: completed, pageCount: pageCount) else { return }
    }
    enqueue { source in
      await ReaderProgressDispatchService.shared.submitPageProgress(source: source, page: page, completed: completed)
      if completed { onCompletion?() }
    }
  }
}
