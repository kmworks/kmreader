import Foundation

nonisolated enum EpubRenderingEngine: String, CaseIterable, Identifiable, Sendable {
  case webView = "webView"
  case coreText = "coreText"

  var id: String { rawValue }

  /// Core Text is the default EPUB engine on iOS and macOS, with WebView as an explicit fallback.
  static var platformDefault: EpubRenderingEngine {
    #if os(iOS) || os(macOS)
      return .coreText
    #else
      return .webView
    #endif
  }

  var displayName: String {
    switch self {
    case .webView:
      return "WebView"
    case .coreText:
      return "Core Text"
    }
  }
}
