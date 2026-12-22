//
// CustomHeaderRedirectDelegate.swift
//

import Foundation

/// Strips per-address custom headers when a redirect leaves the host they
/// were configured for, so secrets never follow a redirect to another
/// host. Same-host redirects keep them (authenticating proxies may
/// redirect within their own host).
nonisolated final class CustomHeaderRedirectDelegate: NSObject, URLSessionTaskDelegate {
  private let headerNames: @Sendable () -> [String]

  init(headerNames: @escaping @Sendable () -> [String]) {
    self.headerNames = headerNames
  }

  convenience init(headers: [CustomHTTPHeader]) {
    let names = headers.map(\.name)
    self.init(headerNames: { names })
  }

  func urlSession(
    _ session: URLSession,
    task: URLSessionTask,
    willPerformHTTPRedirection response: HTTPURLResponse,
    newRequest request: URLRequest,
    completionHandler: @escaping (URLRequest?) -> Void
  ) {
    completionHandler(
      Self.strippingCustomHeaders(
        from: request,
        originalHost: task.originalRequest?.url?.host,
        headerNames: headerNames()))
  }

  /// Shared by delegates that already own a session (progress/download
  /// delegates, background downloads) and cannot use this class directly.
  static func strippingCustomHeaders(
    from request: URLRequest,
    originalHost: String?,
    headerNames: [String]
  ) -> URLRequest {
    guard originalHost?.lowercased() != request.url?.host?.lowercased() else {
      return request
    }
    var stripped = request
    for name in headerNames {
      stripped.setValue(nil, forHTTPHeaderField: name)
    }
    return stripped
  }
}
