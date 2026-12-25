//
// ReaderApplePencilInputModifier.swift
//
//

#if os(iOS)
  import SwiftUI

  struct ReaderApplePencilInputModifier: ViewModifier {
    @AppStorage("pencilSqueezeEnabled")
    private var squeezeEnabled: Bool = AppConfig.pencilSqueezeEnabled
    @AppStorage("pencilSqueezeSingleAction")
    private var singleSqueezeAction: ReaderPencilAction = AppConfig.pencilSqueezeSingleAction
    @AppStorage("pencilSqueezeDoubleAction")
    private var doubleSqueezeAction: ReaderPencilAction = AppConfig.pencilSqueezeDoubleAction
    @AppStorage("pencilSqueezeLongAction")
    private var longSqueezeAction: ReaderPencilAction = AppConfig.pencilSqueezeLongAction
    @AppStorage("pencilDoubleTapEnabled") private var doubleTapEnabled: Bool = false
    @AppStorage("pencilDoubleTapAction")
    private var doubleTapAction: ReaderPencilAction = AppConfig.pencilDoubleTapAction

    let isEnabled: Bool
    let onAction: (ReaderPencilAction) -> Void

    func body(content: Content) -> some View {
      // Attach UIPencilInteraction only when the user opted in to at least one
      // gesture, so readers never override the system Pencil actions by default.
      content.background(
        ApplePencilInteractionHandler(
          isEnabled: isEnabled && (squeezeEnabled || doubleTapEnabled),
          squeezeEnabled: squeezeEnabled,
          singleSqueezeAction: singleSqueezeAction,
          doubleSqueezeAction: doubleSqueezeAction,
          longSqueezeAction: longSqueezeAction,
          doubleTapEnabled: doubleTapEnabled,
          doubleTapAction: doubleTapAction,
          onAction: onAction
        )
      )
    }
  }

  extension View {
    func readerApplePencilInput(
      isEnabled: Bool,
      onAction: @escaping (ReaderPencilAction) -> Void
    ) -> some View {
      modifier(ReaderApplePencilInputModifier(isEnabled: isEnabled, onAction: onAction))
    }
  }
#endif
