//
// HTTPOrigin.swift
//

import Foundation

/// Decides whether headers scoped to one server address (custom headers,
/// credentials) may be sent to another URL.
nonisolated enum HTTPOrigin {
  /// True when `target` has the same origin (scheme, host, effective port) as
  /// `origin`, or is an http→https upgrade on the same host and default ports.
  /// Downgrades and port changes return false so secrets never leak to
  /// plaintext HTTP or to a different service sharing the host.
  static func allowsScopedHeaders(from origin: URL?, to target: URL?) -> Bool {
    guard let originScheme = origin?.scheme?.lowercased(),
      let originHost = origin?.host?.lowercased(), !originHost.isEmpty,
      let targetScheme = target?.scheme?.lowercased(),
      let targetHost = target?.host?.lowercased(), !targetHost.isEmpty,
      originHost == targetHost
    else { return false }

    let originPort = effectivePort(of: origin, scheme: originScheme)
    let targetPort = effectivePort(of: target, scheme: targetScheme)
    if originScheme == targetScheme {
      return originPort == targetPort
    }
    return originScheme == "http" && targetScheme == "https"
      && originPort == 80 && targetPort == 443
  }

  private static func effectivePort(of url: URL?, scheme: String) -> Int? {
    if let port = url?.port { return port }
    switch scheme {
    case "http": return 80
    case "https": return 443
    default: return nil
    }
  }
}
