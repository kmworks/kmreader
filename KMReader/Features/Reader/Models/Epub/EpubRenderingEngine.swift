import Foundation

nonisolated enum EpubRenderingEngine: String, CaseIterable, Identifiable, Sendable {
  case webView = "webView"
  case coreText = "coreText"

  var id: String { rawValue }

  /// Core Text is the default on iOS; on macOS it is opt-in and WebView stays the default.
  static var platformDefault: EpubRenderingEngine {
    #if os(iOS)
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
