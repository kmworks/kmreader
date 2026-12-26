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
    let onAction: (ReaderPencilAction) -> Void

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
      private enum SqueezeState: Equatable {
        case idle
        /// First squeeze released; waiting out the double-squeeze window.
        case awaitingSecondPress
        /// Pressed; `isSecond` marks a press that began inside the window.
        case pressing(isSecond: Bool)
        /// Press began or was interrupted while suppressed; its release is
        /// consumed so lifting suppression mid-hold never fires a single squeeze.
        case suppressed
      }

      private var isEnabled = false
      private var squeezeEnabled = false
      private var isTextSelectionActive = false
      private var singleSqueezeAction: ReaderPencilAction = .off
      private var doubleSqueezeAction: ReaderPencilAction = .off
      private var longSqueezeAction: ReaderPencilAction = .off
      private var doubleTapEnabled = false
      private var doubleTapAction: ReaderPencilAction = .off
      private var onAction: ((ReaderPencilAction) -> Void)?

      private var squeezeState: SqueezeState = .idle
      /// Event timestamps (`UIPencilInteraction.Squeeze.timestamp`, system uptime),
      /// so classification never depends on main-actor delivery delays.
      private var pressStart: TimeInterval?
      private var windowDeadline: TimeInterval?
      private var consumedLongPress = false
      private var windowTask: Task<Void, Never>?
      private var longPressTask: Task<Void, Never>?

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
        onAction: @escaping (ReaderPencilAction) -> Void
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
        let wasPressing: Bool
        if case .pressing = squeezeState {
          wasPressing = true
        } else {
          wasPressing = false
        }
        resetSqueeze()
        if wasPressing {
          squeezeState = .suppressed
        }
      }

      func handleSqueezeBegan(at timestamp: TimeInterval) {
        guard isEnabled, squeezeEnabled else { return }
        guard !isTextSelectionActive else {
          resetSqueeze()
          squeezeState = .suppressed
          return
        }
        flushExpiredWindowIfNeeded(at: timestamp)
        // A second press starting inside the window replaces the pending single,
        // even if this press is held past the long-squeeze threshold.
        let isSecond = squeezeState == .awaitingSecondPress
        windowTask?.cancel()
        windowTask = nil
        windowDeadline = nil
        longPressTask?.cancel()
        squeezeState = .pressing(isSecond: isSecond)
        pressStart = timestamp
        consumedLongPress = false
        guard longSqueezeAction != .off else {
          longPressTask = nil
          return
        }
        let delay = max(0, timestamp + longSqueezeThreshold - ProcessInfo.processInfo.systemUptime)
        longPressTask = Task { @MainActor [weak self] in
          try? await Task.sleep(for: .seconds(delay))
          guard !Task.isCancelled, let self, case .pressing = self.squeezeState else { return }
          self.longPressTask = nil
          self.pressStart = nil
          self.consumedLongPress = true
          self.squeezeState = .idle
          self.dispatch(self.longSqueezeAction)
        }
      }

      func handleSqueezeEnded(at timestamp: TimeInterval) {
        guard isEnabled, squeezeEnabled else { return }
        guard !isTextSelectionActive else {
          resetSqueeze()
          return
        }
        flushExpiredWindowIfNeeded(at: timestamp)
        longPressTask?.cancel()
        longPressTask = nil

        // The long action already fired for this press; release must not also
        // schedule a single or double squeeze.
        if consumedLongPress {
          consumedLongPress = false
          pressStart = nil
          squeezeState = .idle
          return
        }

        let isSecond: Bool
        let elapsed: TimeInterval
        switch squeezeState {
        case .suppressed:
          // Consume the release of a press that began or was interrupted while
          // suppressed, even if suppression lifted before the Pencil came up.
          squeezeState = .idle
          return
        case .pressing(let second):
          isSecond = second
          elapsed = pressStart.map { max(0, timestamp - $0) } ?? 0
        case .awaitingSecondPress:
          // A discrete `.ended`-only squeeze inside the window is the second press.
          isSecond = true
          elapsed = 0
        case .idle:
          // A quick squeeze can arrive as `.ended` without a preceding `.began`.
          isSecond = false
          elapsed = 0
        }
        pressStart = nil

        // A hold past the threshold is always a long squeeze — even when the long
        // action is Off, it must not fall through to a page turn. If release beats
        // the sleeping task (e.g. while the main thread was busy), fire it here.
        if elapsed >= longSqueezeThreshold {
          windowTask?.cancel()
          windowTask = nil
          windowDeadline = nil
          squeezeState = .idle
          dispatch(longSqueezeAction)
          return
        }

        if isSecond {
          windowTask?.cancel()
          windowTask = nil
          windowDeadline = nil
          squeezeState = .idle
          dispatch(doubleSqueezeAction)
          return
        }

        let deadline = timestamp + doubleSqueezeInterval
        squeezeState = .awaitingSecondPress
        windowDeadline = deadline
        let delay = max(0, deadline - ProcessInfo.processInfo.systemUptime)
        windowTask = Task { @MainActor [weak self] in
          try? await Task.sleep(for: .seconds(delay))
          guard !Task.isCancelled, let self, self.squeezeState == .awaitingSecondPress else { return }
          self.windowTask = nil
          self.windowDeadline = nil
          self.squeezeState = .idle
          self.dispatch(self.singleSqueezeAction)
        }
      }

      func handleSqueezeCancelled() {
        resetSqueeze()
      }

      func handleDoubleTap() {
        guard isEnabled, doubleTapEnabled, !isTextSelectionActive else { return }
        dispatch(doubleTapAction)
      }

      /// If the main actor delayed `windowTask` past its deadline, emit the expired
      /// single squeeze now so the incoming gesture starts fresh instead of pairing
      /// with a stale window.
      private func flushExpiredWindowIfNeeded(at timestamp: TimeInterval) {
        guard squeezeState == .awaitingSecondPress,
          let windowDeadline,
          timestamp > windowDeadline
        else { return }
        windowTask?.cancel()
        windowTask = nil
        self.windowDeadline = nil
        squeezeState = .idle
        dispatch(singleSqueezeAction)
      }

      private func resetSqueeze() {
        windowTask?.cancel()
        windowTask = nil
        windowDeadline = nil
        longPressTask?.cancel()
        longPressTask = nil
        squeezeState = .idle
        pressStart = nil
        consumedLongPress = false
      }

      private func dispatch(_ action: ReaderPencilAction) {
        guard isEnabled, !isTextSelectionActive, action != .off else { return }
        onAction?(action)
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
