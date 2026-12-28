//
// ApplePencilInteractionHandler.swift
//
//

#if os(iOS)
  import SwiftUI
  import UIKit

  /// Captures Apple Pencil interactions and dispatches them to reader actions.
  /// Rendered as a transparent, non-hit-testing background view.
  struct ApplePencilInteractionHandler: UIViewRepresentable {
    let isEnabled: Bool
    let squeezeEnabled: Bool
    let singleSqueezeAction: ReaderPencilAction
    let doubleSqueezeAction: ReaderPencilAction
    let longSqueezeAction: ReaderPencilAction
    let doubleTapEnabled: Bool
    let doubleTapAction: ReaderPencilAction
    let onAction: (ReaderPencilAction, ReaderNavigationAction) -> Void

    func makeCoordinator() -> Coordinator {
      Coordinator()
    }

    func makeUIView(context: Context) -> PencilInteractionView {
      let view = PencilInteractionView()
      view.coordinator = context.coordinator
      view.setInteractionEnabled(isEnabled)
      return view
    }

    func updateUIView(_ uiView: PencilInteractionView, context: Context) {
      context.coordinator.update(
        isEnabled: isEnabled,
        squeezeEnabled: squeezeEnabled,
        singleSqueezeAction: singleSqueezeAction,
        doubleSqueezeAction: doubleSqueezeAction,
        longSqueezeAction: longSqueezeAction,
        doubleTapEnabled: doubleTapEnabled,
        doubleTapAction: doubleTapAction,
        onAction: onAction
      )
      uiView.setInteractionEnabled(isEnabled)
    }

    static func dismantleUIView(_ uiView: PencilInteractionView, coordinator: Coordinator) {
      coordinator.dismantle()
      uiView.setInteractionEnabled(false)
    }

    @MainActor
    final class Coordinator: NSObject {
      /// Explicit squeeze state so single, double, and long squeezes stay mutually
      /// exclusive even when `.began` is skipped or a long press is released late.
      private enum SqueezeState {
        case idle
        case pressing(ReaderNavigationAction, start: TimeInterval, isSecond: Bool)
        case awaitingSecondPress(ReaderNavigationAction, deadline: TimeInterval)
        case consumingRelease
      }

      private var isEnabled = false
      private var squeezeEnabled = false
      private var isTextSelectionActive = false
      private var singleSqueezeAction: ReaderPencilAction = .off
      private var doubleSqueezeAction: ReaderPencilAction = .off
      private var longSqueezeAction: ReaderPencilAction = .off
      private var doubleTapEnabled = false
      private var doubleTapAction: ReaderPencilAction = .off
      private var onAction: ((ReaderPencilAction, ReaderNavigationAction) -> Void)?

      private var squeezeState: SqueezeState = .idle
      private var decision: Task<Void, Never>?

      private let doubleSqueezeInterval: TimeInterval = 0.3
      private let longSqueezeThreshold: TimeInterval = 0.5

      nonisolated override init() {}

      func update(
        isEnabled: Bool,
        squeezeEnabled: Bool,
        singleSqueezeAction: ReaderPencilAction,
        doubleSqueezeAction: ReaderPencilAction,
        longSqueezeAction: ReaderPencilAction,
        doubleTapEnabled: Bool,
        doubleTapAction: ReaderPencilAction,
        onAction: @escaping (ReaderPencilAction, ReaderNavigationAction) -> Void
      ) {
        self.isEnabled = isEnabled
        self.squeezeEnabled = squeezeEnabled
        self.singleSqueezeAction = singleSqueezeAction
        self.doubleSqueezeAction = doubleSqueezeAction
        self.longSqueezeAction = longSqueezeAction
        self.doubleTapEnabled = doubleTapEnabled
        self.doubleTapAction = doubleTapAction
        self.onAction = onAction
        if !isEnabled || !squeezeEnabled {
          resetSqueeze()
        }
      }

      func dismantle() {
        isEnabled = false
        onAction = nil
        resetSqueeze()
      }

      /// Mirrors `KeyboardEventHandler`: while CoreText text selection is active,
      /// gestures stay suppressed so a squeeze never turns the page out from under it.
      func setTextSelectionActive(_ active: Bool) {
        guard isTextSelectionActive != active else { return }
        isTextSelectionActive = active
        guard active else { return }
        let holdsRelease: Bool
        switch squeezeState {
        case .pressing, .consumingRelease:
          holdsRelease = true
        case .idle, .awaitingSecondPress:
          holdsRelease = false
        }
        resetSqueeze()
        // A press held across selection changes keeps swallowing its release.
        if holdsRelease {
          squeezeState = .consumingRelease
        }
      }

      func handleSqueezeBegan(at timestamp: TimeInterval) {
        guard isEnabled, squeezeEnabled else { return }
        guard !isTextSelectionActive else {
          resetSqueeze()
          squeezeState = .consumingRelease
          return
        }
        let pending = takePendingPress(at: timestamp)
        let input = pending ?? ReaderNavigationAction()
        squeezeState = .pressing(input, start: timestamp, isSecond: pending != nil)
        guard longSqueezeAction != .off else { return }
        scheduleDecision(at: timestamp + longSqueezeThreshold)
      }

      func handleSqueezeEnded(at timestamp: TimeInterval) {
        guard isEnabled, squeezeEnabled else { return }
        guard !isTextSelectionActive else {
          resetSqueeze()
          return
        }
        let input: ReaderNavigationAction
        switch squeezeState {
        case .consumingRelease:
          resetSqueeze()
          return
        case .pressing(let press, let start, let second):
          resetSqueeze()
          // The release can arrive before the scheduled decision on a busy main actor.
          if timestamp - start >= longSqueezeThreshold {
            dispatch(longSqueezeAction, input: press)
            return
          }
          if second {
            dispatch(doubleSqueezeAction, input: press)
            return
          }
          input = press
        case .awaitingSecondPress, .idle:
          // A discrete squeeze may arrive without a began event.
          if let first = takePendingPress(at: timestamp) {
            dispatch(doubleSqueezeAction, input: first)
            return
          }
          input = ReaderNavigationAction()
        }
        let deadline = timestamp + doubleSqueezeInterval
        squeezeState = .awaitingSecondPress(input, deadline: deadline)
        scheduleDecision(at: deadline)
      }

      func handleSqueezeCancelled() {
        resetSqueeze()
      }

      func handleDoubleTap() {
        guard isEnabled, doubleTapEnabled, !isTextSelectionActive else { return }
        dispatch(doubleTapAction, input: ReaderNavigationAction())
      }

      private func takePendingPress(at timestamp: TimeInterval) -> ReaderNavigationAction? {
        let previous = squeezeState
        resetSqueeze()
        guard case .awaitingSecondPress(let input, let deadline) = previous else { return nil }
        if timestamp <= deadline { return input }
        dispatch(singleSqueezeAction, input: input)
        return nil
      }

      private func scheduleDecision(at deadline: TimeInterval) {
        let delay = max(0, deadline - ProcessInfo.processInfo.systemUptime)
        decision = Task { @MainActor [weak self] in
          try? await Task.sleep(for: .seconds(delay))
          guard !Task.isCancelled, let self else { return }
          self.decision = nil
          switch self.squeezeState {
          case .pressing(let input, _, _):
            self.squeezeState = .consumingRelease
            self.dispatch(self.longSqueezeAction, input: input)
          case .awaitingSecondPress(let input, _):
            self.squeezeState = .idle
            self.dispatch(self.singleSqueezeAction, input: input)
          case .idle, .consumingRelease:
            break
          }
        }
      }

      private func resetSqueeze() {
        decision?.cancel()
        decision = nil
        squeezeState = .idle
      }

      private func dispatch(_ action: ReaderPencilAction, input: ReaderNavigationAction) {
        guard isEnabled, !isTextSelectionActive, action != .off else { return }
        onAction?(action, input)
      }
    }

    final class PencilInteractionView: UIView {
      weak var coordinator: Coordinator?
      private var interaction: UIPencilInteraction?

      override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .clear
        isOpaque = false
        accessibilityElementsHidden = true
      }

      required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
      }

      override func hitTest(_ point: CGPoint, with event: UIEvent?) -> UIView? {
        nil
      }

      override func didMoveToWindow() {
        super.didMoveToWindow()
        NotificationCenter.default.removeObserver(self, name: .readerTextSelectionDidBegin, object: nil)
        NotificationCenter.default.removeObserver(self, name: .readerTextSelectionDidDismiss, object: nil)
        coordinator?.setTextSelectionActive(false)
        // Notifications carry the selection surface's window so other reader windows keep Pencil input.
        guard let window else { return }
        NotificationCenter.default.addObserver(
          self,
          selector: #selector(handleTextSelectionDidBegin),
          name: .readerTextSelectionDidBegin,
          object: window
        )
        NotificationCenter.default.addObserver(
          self,
          selector: #selector(handleTextSelectionDidDismiss),
          name: .readerTextSelectionDidDismiss,
          object: window
        )
      }

      @objc private func handleTextSelectionDidBegin() {
        coordinator?.setTextSelectionActive(true)
      }

      @objc private func handleTextSelectionDidDismiss() {
        coordinator?.setTextSelectionActive(false)
      }

      func setInteractionEnabled(_ enabled: Bool) {
        if enabled {
          guard interaction == nil else { return }
          let pencilInteraction = UIPencilInteraction(delegate: self)
          addInteraction(pencilInteraction)
          interaction = pencilInteraction
        } else {
          guard let interaction else { return }
          removeInteraction(interaction)
          self.interaction = nil
        }
      }
    }
  }

  // MARK: - UIPencilInteractionDelegate

  extension ApplePencilInteractionHandler.PencilInteractionView: UIPencilInteractionDelegate {
    @MainActor
    func pencilInteraction(
      _ interaction: UIPencilInteraction,
      didReceiveSqueeze squeeze: UIPencilInteraction.Squeeze
    ) {
      // Respect the system-wide preference to ignore pencil squeezes (HIG).
      guard window?.isKeyWindow == true,
        UIPencilInteraction.preferredSqueezeAction != .ignore
      else { return }
      switch squeeze.phase {
      case .began:
        coordinator?.handleSqueezeBegan(at: squeeze.timestamp)
      case .changed:
        // Pressure updates while held: keep the long-squeeze timer running.
        break
      case .ended:
        coordinator?.handleSqueezeEnded(at: squeeze.timestamp)
      case .cancelled:
        coordinator?.handleSqueezeCancelled()
      @unknown default:
        coordinator?.handleSqueezeCancelled()
      }
    }

    @MainActor
    func pencilInteraction(
      _ interaction: UIPencilInteraction,
      didReceiveTap tap: UIPencilInteraction.Tap
    ) {
      // Respect the system-wide preference to ignore pencil double taps (HIG).
      guard window?.isKeyWindow == true,
        UIPencilInteraction.preferredTapAction != .ignore
      else { return }
      coordinator?.handleDoubleTap()
    }
  }
#endif
