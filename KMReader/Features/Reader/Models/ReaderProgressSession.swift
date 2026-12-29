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

  init(_ opening: ReaderOpeningPosition) {
    source = opening.source
    gate = ReaderProgressRecordingGate(wasInProgress: opening.isInProgress)
  }

  func close() { source.close() }

  func establishStart(_ position: Position) {
    if start == nil { start = position }
  }

  func beginNavigation(_ action: ReaderNavigationAction, from position: Position) -> Bool {
    guard let accepted = source.accepting(action) else { return false }
    guard accepted !== source else {
      establishStart(position)
      return true
    }
    source = accepted
    gate = ReaderProgressRecordingGate(wasInProgress: false)
    start = position
    enteredBackwards = false
    return true
  }

  func admit(distance: Int, completed: Bool, pageCount: Int?) -> Bool {
    guard source.isOpen,
      gate.allowsRecording(distance: distance, completed: completed, pageCount: pageCount)
    else { return false }
    gate.markRecorded()
    return true
  }

  func choose(_ position: Position) {
    guard source.isOpen else { return }
    start = position
    gate.markRecorded()
  }

  func enqueue(_ save: @escaping @MainActor (ReaderProgressSource) async -> Void) {
    guard source.isOpen else { return }
    pendingSave = Task { [pendingSave, source] in
      await pendingSave?.value
      await save(source)
    }
  }
}

extension ReaderProgressSession where Position == Int {
  /// Records a landing on `page` (the focused page, which owns the session baseline and
  /// movement distance). When `showsFinalPage` is set — a spread that displays the book's
  /// last page — the saved position is the final page and counts as completion.
  func navigate(
    _ action: ReaderNavigationAction, to page: Int, from previous: Int?, enteringBackwards: Bool = false,
    showsFinalPage: Bool = false,
    finalPage: Int, pageCount: Int, onCompletion: (@MainActor () -> Void)? = nil
  ) {
    guard beginNavigation(action, from: previous ?? page) else { return }
    if previous == nil {
      if enteringBackwards || enteredBackwards {
        start = page
        gate = ReaderProgressRecordingGate(wasInProgress: false)
      }
      enteredBackwards = enteringBackwards
    }
    let recordedPage = showsFinalPage ? max(page, finalPage) : page
    let completed = recordedPage >= finalPage
    let baseline = start ?? page
    if enteredBackwards {
      guard gate.allowsRecording(page: page, landingPage: baseline, finalPage: finalPage) else { return }
      gate.markRecorded()
    } else {
      guard admit(distance: abs(page - baseline), completed: completed, pageCount: pageCount) else { return }
    }
    enqueue { source in
      await ReaderProgressDispatchService.shared.submitPageProgress(
        source: source, page: recordedPage, completed: completed)
      if completed { onCompletion?() }
    }
  }
}
