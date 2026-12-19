//
// InstanceSwitchPolicy.swift
//

/// How `AuthViewModel.switchTo` behaves, depending on whether anyone is watching.
enum InstanceSwitchPolicy {
  case interactive
  /// A bounded, silent switch: a short timeout, no alternate endpoints, and no
  /// alerts or toasts.
  case automatic

  var timeout: Double {
    switch self {
    case .interactive:
      return AppConfig.authTimeout
    case .automatic:
      return 3
    }
  }

  var triesAlternateEndpoints: Bool {
    self == .interactive
  }

  var isQuiet: Bool {
    self == .automatic
  }
}
