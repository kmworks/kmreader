//
// CustomHeaderRedirectDelegate.swift
//

import Foundation

/// Drops per-address custom headers and credentials when a redirect leaves
/// the original origin (see `HTTPOrigin`), so secrets never follow a redirect
/// to another host, a different port, or plaintext HTTP. Same-origin
/// redirects (and http→https upgrades on the same host) keep them, since
/// authenticating proxies may redirect within their own origin.
nonisolated final class CustomHeaderRedirectDelegate: NSObject, URLSessionTaskDelegate {
  /// Standard request headers that are safe to forward across origins.
  private static let crossOriginSafeHeaderNames: Set<String> = [
    "accept",
    "accept-encoding",
    "accept-language",
    "cache-control",
    "content-length",
    "content-type",
    "if-modified-since",
    "if-none-match",
    "if-range",
    "last-event-id",
    "pragma",
    "range",
    "user-agent",
  ]

  func urlSession(
    _ session: URLSession,
    task: URLSessionTask,
    willPerformHTTPRedirection response: HTTPURLResponse,
    newRequest request: URLRequest,
    completionHandler: @escaping (URLRequest?) -> Void
  ) {
    completionHandler(
      Self.strippingSensitiveHeaders(
        from: request,
        originalURL: task.originalRequest?.url))
  }

  /// Shared by delegates that already own a session (progress/download
  /// delegates, background downloads) and cannot use this class directly.
  /// Strips by allowlist instead of the currently configured header names, so
  /// an endpoint switch mid-redirect cannot leave old secrets attached and
  /// `X-Auth-Token` / `X-API-Key` never leak cross-origin either.
  static func strippingSensitiveHeaders(
    from request: URLRequest,
    originalURL: URL?
  ) -> URLRequest {
    guard !HTTPOrigin.allowsScopedHeaders(from: originalURL, to: request.url),
      let headerNames = request.allHTTPHeaderFields?.keys
    else {
      return request
    }
    var stripped = request
    for name in headerNames where !crossOriginSafeHeaderNames.contains(name.lowercased()) {
      stripped.setValue(nil, forHTTPHeaderField: name)
    }
    return stripped
  }
}
