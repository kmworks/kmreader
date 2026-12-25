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
      if #available(iOS 17.5, *) {
        view.setInteractionEnabled(isEnabled)
      }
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
      if #available(iOS 17.5, *) {
        uiView.setInteractionEnabled(isEnabled)
      }
    }

    static func dismantleUIView(_ uiView: PencilInteractionView, coordinator: Coordinator) {
      coordinator.invalidateTimers()
      if #available(iOS 17.5, *) {
        uiView.setInteractionEnabled(false)
      }
    }

    @MainActor
    final class Coordinator: NSObject {
      private var isEnabled = false
      private var squeezeEnabled = false
      private var singleSqueezeAction: ReaderPencilAction = .off
      private var doubleSqueezeAction: ReaderPencilAction = .off
      private var longSqueezeAction: ReaderPencilAction = .off
      private var doubleTapEnabled = false
      private var doubleTapAction: ReaderPencilAction = .off
      private var onAction: ((ReaderPencilAction) -> Void)?

      private var squeezeTimer: Timer?
      private var longSqueezeTimer: Timer?
      private var squeezeStartTime: Date?
      private var pendingDoubleSqueeze = false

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
        if !isEnabled {
          invalidateTimers()
        }
      }

      func invalidateTimers() {
        squeezeTimer?.invalidate()
        squeezeTimer = nil
        longSqueezeTimer?.invalidate()
        longSqueezeTimer = nil
        squeezeStartTime = nil
        pendingDoubleSqueeze = false
      }

      func handleSqueezeBegan() {
        guard isEnabled, squeezeEnabled else { return }
        // A second press starting inside the double-squeeze window replaces the
        // pending single-squeeze timer, even if this press is held longer.
        pendingDoubleSqueeze = squeezeTimer != nil
        squeezeTimer?.invalidate()
        squeezeTimer = nil
        squeezeStartTime = Date()
        longSqueezeTimer?.invalidate()
        longSqueezeTimer = nil
        guard longSqueezeAction != .off else { return }
        longSqueezeTimer = Timer.scheduledTimer(
          withTimeInterval: longSqueezeThreshold,
          repeats: false
        ) { [weak self] _ in
          Task { @MainActor in
            guard let self else { return }
            self.longSqueezeTimer = nil
            self.squeezeStartTime = nil
            self.pendingDoubleSqueeze = false
            self.dispatch(self.longSqueezeAction)
          }
        }
      }

      func handleSqueezeEnded() {
        guard isEnabled, squeezeEnabled else { return }
        // A quick squeeze can arrive as `.ended` without a preceding `.began`;
        // treat it as a short press instead of dropping it.
        let duration = squeezeStartTime.map { Date().timeIntervalSince($0) } ?? 0
        squeezeStartTime = nil
        longSqueezeTimer?.invalidate()
        longSqueezeTimer = nil

        if duration >= longSqueezeThreshold {
          // The long squeeze timer already dispatched its action (or long
          // squeeze is off and an over-threshold hold triggers nothing).
          pendingDoubleSqueeze = false
          return
        }

        if pendingDoubleSqueeze {
          pendingDoubleSqueeze = false
          dispatch(doubleSqueezeAction)
        } else {
          squeezeTimer = Timer.scheduledTimer(
            withTimeInterval: doubleSqueezeInterval,
            repeats: false
          ) { [weak self] _ in
            Task { @MainActor in
              guard let self else { return }
              self.squeezeTimer = nil
              self.dispatch(self.singleSqueezeAction)
            }
          }
        }
      }

      func handleSqueezeCancelled() {
        invalidateTimers()
      }

      func handleDoubleTap() {
        guard isEnabled, doubleTapEnabled else { return }
        dispatch(doubleTapAction)
      }

      private func dispatch(_ action: ReaderPencilAction) {
        guard isEnabled, action != .off else { return }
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

      @available(iOS 17.5, *)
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
    @available(iOS 17.5, *)
    func pencilInteraction(
      _ interaction: UIPencilInteraction,
      didReceiveSqueeze squeeze: UIPencilInteraction.Squeeze
    ) {
      // Respect the system-wide preference to ignore pencil squeezes (HIG).
      guard UIPencilInteraction.preferredSqueezeAction != .ignore else { return }
      switch squeeze.phase {
      case .began:
        coordinator?.handleSqueezeBegan()
      case .changed:
        // Pressure updates while held: keep the long-squeeze timer running.
        break
      case .ended:
        coordinator?.handleSqueezeEnded()
      case .cancelled:
        coordinator?.handleSqueezeCancelled()
      @unknown default:
        coordinator?.handleSqueezeCancelled()
      }
    }

    @MainActor
    @available(iOS 17.5, *)
    func pencilInteraction(
      _ interaction: UIPencilInteraction,
      didReceiveTap tap: UIPencilInteraction.Tap
    ) {
      // Respect the system-wide preference to ignore pencil double taps (HIG).
      guard UIPencilInteraction.preferredTapAction != .ignore else { return }
      coordinator?.handleDoubleTap()
    }
  }
#endif
