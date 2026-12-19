//
// InstanceSwitchPolicy.swift
//

/// How `AuthViewModel.switchTo` behaves, depending on whether anyone is watching.
enum InstanceSwitchPolicy {
  case interactive
  /// A bounded, silent switch: a short timeout, no retries, no alternate
  /// endpoints, and no alerts or toasts.
  case automatic

  var timeout: Double {
    switch self {
    case .interactive:
      return AppConfig.authTimeout
    case .automatic:
      return 3
    }
  }

  /// Nil uses the user's configured API retry count.
  var maxRetryCount: Int? {
    switch self {
    case .interactive:
      return nil
    case .automatic:
      return 0
    }
  }

  var triesAlternateEndpoints: Bool {
    self == .interactive
  }

  var isQuiet: Bool {
    self == .automatic
  }
}
