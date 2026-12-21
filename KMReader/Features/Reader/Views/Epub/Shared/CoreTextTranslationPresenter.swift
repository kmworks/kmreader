#if os(iOS) || os(macOS)
  import CoreGraphics
  import Foundation

  /// Bridges UIKit/AppKit CoreText selection actions to SwiftUI's system
  /// translation popover (`.translationPresentation`, iOS 17.4+ / macOS 14.4+).
  @MainActor
  @Observable
  final class CoreTextTranslationPresenter {
    static var isSupported: Bool {
      if #available(iOS 17.4, macOS 14.4, *) { return true }
      return false
    }

    var isPresented = false
    private(set) var text = ""
    /// Selection rect in the presenting view's top-left coordinate space.
    private(set) var anchor: CGRect = .zero

    func present(_ text: String, anchor: CGRect) {
      guard Self.isSupported else { return }
      self.text = text
      self.anchor = anchor
      isPresented = true
    }

    func dismiss() {
      isPresented = false
    }
  }
#endif
