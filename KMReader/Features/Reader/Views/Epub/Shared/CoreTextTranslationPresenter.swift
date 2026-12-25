#if os(iOS) || os(macOS)
  import CoreGraphics
  import Foundation

  /// Bridges UIKit/AppKit CoreText selection actions to SwiftUI's system
  /// translation popover (`.translationPresentation`).
  @MainActor
  @Observable
  final class CoreTextTranslationPresenter {
    var isPresented = false
    private(set) var text = ""
    /// Selection rect in the presenting view's top-left coordinate space.
    private(set) var anchor: CGRect = .zero

    func present(_ text: String, anchor: CGRect) {
      self.text = text
      self.anchor = anchor
      isPresented = true
    }

    func dismiss() {
      isPresented = false
    }
  }
#endif
