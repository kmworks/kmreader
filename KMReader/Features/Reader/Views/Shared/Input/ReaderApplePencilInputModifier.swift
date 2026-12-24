//
// ReaderApplePencilInputModifier.swift
//
//

#if os(iOS)
  import SwiftUI

  struct ReaderApplePencilInputModifier: ViewModifier {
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
      content.background(
        ApplePencilInteractionHandler(
          isEnabled: isEnabled,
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
