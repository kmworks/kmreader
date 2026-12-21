#if os(macOS)
  import Foundation

  /// Bridges AppKit CoreText selection actions to SwiftUI's system translation
  /// popover (`.translationPresentation`, macOS 14.4+).
  @MainActor
  @Observable
  final class CoreTextTranslationPresenter {
    static var isSupported: Bool {
      if #available(macOS 14.4, *) { return true }
      return false
    }

    var isPresented = false
    private(set) var text = ""

    func present(_ text: String) {
      guard Self.isSupported else { return }
      self.text = text
      isPresented = true
    }
  }
#endif
