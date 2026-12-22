//
// Current.swift
//
//

import Foundation

struct Current: Equatable, Sendable {
  /// Invariant: always stored without trailing slashes (see
  /// `normalizeServerURL`). Consumers build request URLs via naive
  /// concatenation (`serverURL + "/api/..."`); a trailing slash here
  /// produces `//api/...`, which Komga (Spring Boot) rejects with an
  /// opaque 400 via Spring Security's StrictHttpFirewall. Both inits
  /// normalize on assignment; `APIClient.setServer` normalizes the only
  /// post-init write. New write paths must go through
  /// `normalizeServerURL` as well.
  var serverURL: String = ""
  var serverDisplayName: String = ""
  var authToken: String = ""
  var authMethod: AuthenticationMethod = .basicAuth
  var username: String = ""
  var userId: String = ""
  var roles: [String] = []
  var isAdmin: Bool = false
  var instanceId: String = ""
  var sessionToken: String = ""
  /// Custom headers of the active server address. Kept in sync with the
  /// active endpoint whenever the route changes; request builders read
  /// them from here so every channel sends the same set.
  var customHeaders: [CustomHTTPHeader] = []
  /// Whether the instance is a protected server. External surfaces (Live
  /// Activities, Handoff) read it synchronously to stay off protected content.
  var protected: Bool = false

  nonisolated init() {}

  init(
    serverURL: String = "",
    serverDisplayName: String = "",
    authToken: String = "",
    authMethod: AuthenticationMethod = .basicAuth,
    username: String = "",
    userId: String = "",
    roles: [String] = [],
    isAdmin: Bool = false,
    instanceId: String = "",
    sessionToken: String = "",
    protected: Bool = false
  ) {
    self.serverURL = Self.normalizeServerURL(serverURL)
    self.serverDisplayName = serverDisplayName
    self.authToken = authToken
    self.authMethod = authMethod
    self.username = username
    self.userId = userId
    self.roles = roles
    self.isAdmin = isAdmin
    self.instanceId = instanceId
    self.sessionToken = sessionToken
    self.protected = protected
  }

  nonisolated var isLocal: Bool {
    instanceId == LocalInstance.instanceId
  }

  /// The active server address as one value, pairing `serverURL` with its
  /// custom headers for requests that target an explicit endpoint.
  nonisolated var endpoint: ServerEndpoint {
    ServerEndpoint(url: serverURL, customHeaders: customHeaders)
  }

  /// Point the active route at `endpoint` so `serverURL` and `customHeaders`
  /// always change together.
  nonisolated mutating func setRoute(to endpoint: ServerEndpoint) {
    serverURL = endpoint.normalizedURL
    customHeaders = CustomHTTPHeader.normalized(endpoint.customHeaders)
  }

  nonisolated var userRoles: [UserRole] {
    roles.map { UserRole(rawValue: $0) }
  }

  mutating func updateMetadata(from user: User) {
    self.userId = user.id
    self.roles = user.roles
    self.isAdmin = user.isAdmin
    self.username = user.email
  }

  mutating func clearUserMetadata() {
    self.userId = ""
    self.roles = []
    self.isAdmin = false
  }

  mutating func reset() {
    let savedURL = serverURL
    self = Current()
    self.serverURL = savedURL
  }

  /// Canonical server-URL normalization: strip stray whitespace and ALL
  /// trailing slashes (`while`, not `if`, so `host///` also collapses).
  /// Reverse-proxy subpaths are preserved: `https://host/komga/` becomes
  /// `https://host/komga`, and every consumer-supplied path starts with
  /// `/`, so concatenation stays correct for both root and subpath setups.
  nonisolated static func normalizeServerURL(_ url: String) -> String {
    var normalized = url.trimmingCharacters(in: .whitespacesAndNewlines)
    while normalized.hasSuffix("/") {
      normalized.removeLast()
    }
    return normalized
  }
}

extension Current: RawRepresentable {
  public typealias RawValue = String

  public nonisolated init?(rawValue: String) {
    guard let data = rawValue.data(using: .utf8),
      let dict = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
    else {
      return nil
    }

    // Normalizing here self-heals installs that persisted a slashed URL
    // before normalization existed: `AppConfig.current` re-decodes through
    // this init on every read, so no migration or re-login is needed.
    self.serverURL = Self.normalizeServerURL(dict["serverURL"] as? String ?? "")
    self.serverDisplayName = dict["serverDisplayName"] as? String ?? ""
    self.authToken = dict["authToken"] as? String ?? ""
    if let methodRaw = dict["authMethod"] as? String {
      self.authMethod = AuthenticationMethod(rawValue: methodRaw) ?? .basicAuth
    }
    self.username = dict["username"] as? String ?? ""
    self.userId = dict["userId"] as? String ?? ""
    self.roles = dict["roles"] as? [String] ?? []
    self.isAdmin = dict["isAdmin"] as? Bool ?? false
    self.instanceId = dict["instanceId"] as? String ?? ""
    self.sessionToken = dict["sessionToken"] as? String ?? ""
    self.protected = dict["protected"] as? Bool ?? false
    self.customHeaders = CustomHTTPHeader.decode(dict["customHeaders"])
  }

  public nonisolated var rawValue: String {
    let dict: [String: Any] = [
      "authMethod": authMethod.rawValue,
      "authToken": authToken,
      "customHeaders": CustomHTTPHeader.encode(customHeaders),
      "instanceId": instanceId,
      "isAdmin": isAdmin,
      "protected": protected,
      "roles": roles,
      "serverURL": serverURL,
      "serverDisplayName": serverDisplayName,
      "sessionToken": sessionToken,
      "userId": userId,
      "username": username,
    ]

    guard let data = try? JSONSerialization.data(withJSONObject: dict, options: [.sortedKeys]),
      let result = String(data: data, encoding: .utf8)
    else {
      return "{}"
    }
    return result
  }
}
