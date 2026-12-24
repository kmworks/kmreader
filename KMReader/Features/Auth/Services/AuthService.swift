//
// AuthService.swift
//
//

import Foundation
import OSLog

nonisolated enum AuthService {
  private static let apiClient = APIClient.shared
  private static let logger = AppLogger(.auth)

  static func login(
    username: String,
    password: String,
    endpoint: ServerEndpoint,
    rememberMe: Bool = true,
    timeout: TimeInterval? = nil
  )
    async throws -> (user: User, authToken: String, sessionToken: String)
  {
    // Create basic auth token
    let credentials = "\(username):\(password)"
    guard let credentialsData = credentials.data(using: .utf8) else {
      throw APIError.invalidURL
    }
    let base64Credentials = credentialsData.base64EncodedString()

    // 1. Validate server connection (unauthenticated)
    _ = try await validate(endpoint: endpoint)

    // 2. Perform stateful login to establish session cookies
    logger.info("🔐 Establishing session for \(username) at \(endpoint.normalizedURL)")
    let session = try await establishSession(
      endpoint: endpoint, authToken: base64Credentials, authMethod: .basicAuth,
      rememberMe: rememberMe, timeout: timeout)

    logger.info("✅ Session established for \(username)")
    return (user: session.user, authToken: base64Credentials, sessionToken: session.sessionToken)
  }

  static func loginWithAPIKey(
    apiKey: String,
    endpoint: ServerEndpoint,
    rememberMe: Bool = true,
    timeout: TimeInterval? = nil
  )
    async throws -> (user: User, apiKey: String, sessionToken: String)
  {
    // 1. Validate server connection (unauthenticated)
    _ = try await validate(endpoint: endpoint)

    // 2. Perform stateful login to establish session cookies
    logger.info("🔐 Establishing session with API Key at \(endpoint.normalizedURL)")
    let session = try await establishSession(
      endpoint: endpoint, authToken: apiKey, authMethod: .apiKey,
      rememberMe: rememberMe, timeout: timeout)

    logger.info("✅ Session established with API Key")
    return (user: session.user, apiKey: apiKey, sessionToken: session.sessionToken)
  }

  /// Authenticates against `endpoint` and returns the user and the session
  /// token the server issued. `AppConfig.current` stays untouched until the
  /// caller publishes the new server.
  static func establishSession(
    endpoint: ServerEndpoint, authToken: String, authMethod: AuthenticationMethod = .basicAuth,
    rememberMe: Bool = true, timeout: TimeInterval? = nil, maxRetryCount: Int? = nil
  ) async throws -> (user: User, sessionToken: String) {
    let queryItems = [URLQueryItem(name: "remember-me", value: rememberMe ? "true" : "false")]

    // Use X-Auth-Token to explicitly request a session ID in the response
    let headers = ["X-Auth-Token": ""]

    return try await apiClient.performLogin(
      endpoint: endpoint,
      path: "/api/v2/users/me",
      method: "GET",
      authToken: authToken,
      authMethod: authMethod,
      queryItems: queryItems,
      headers: headers,
      timeout: timeout,
      maxRetryCount: maxRetryCount
    )
  }

  /// Ends the session remotely and clears local auth data. `expectedInstanceId`
  /// pins the session this logout belongs to (pass `""` when the caller already
  /// cleared `current.instanceId`): if another sign-in has taken over by the time
  /// this runs, neither the request nor the cleanup touches it.
  @concurrent
  static func logout(clearCurrent: Bool = false, expectedInstanceId: String? = nil) async throws {
    let expected = expectedInstanceId ?? AppConfig.current.instanceId
    guard AppConfig.current.instanceId == expected else { return }
    do {
      // Best effort: local state is cleared either way, so callers such as an
      // instance switch must not wait out full timeouts and retries.
      let _: EmptyResponse = try await apiClient.request(
        path: "/api/logout",
        method: "POST",
        timeout: 3,
        maxRetryCount: 0,
        category: .general
      )
    } catch {
      // Continue even if logout API fails
    }

    // Clear local data, unless it already belongs to the next sign-in
    guard AppConfig.current.instanceId == expected else { return }
    apiClient.setAuthToken("")
    await AppConfig.clearAuthData(clearCurrent: clearCurrent)
  }

  static func validate(endpoint: ServerEndpoint) async throws {
    // Validate server connection using unauthenticated request
    // /api/v1/client-settings/global/list allows unauthenticated access
    logger.info("📡 Testing connection to \(endpoint.normalizedURL)")

    // Use ephemeral session to avoid any side effects
    let _: [String: ClientSettingDto] = try await apiClient.performLoginTemporary(
      endpoint: endpoint,
      path: "/api/v1/client-settings/global/list",
      method: "GET"
    )
    logger.info("✅ Server connection successful")
  }

  static func getClaimStatus(endpoint: ServerEndpoint) async throws -> ClaimStatus {
    try await apiClient.performLoginTemporary(
      endpoint: endpoint,
      path: "/api/v1/claim",
      method: "GET"
    )
  }

  // Komga passes the initial admin credentials as headers, not a body
  static func claimServer(
    endpoint: ServerEndpoint, email: String, password: String
  ) async throws -> User {
    let headers = ["X-Komga-Email": email, "X-Komga-Password": password]
    return try await apiClient.performLoginTemporary(
      endpoint: endpoint,
      path: "/api/v1/claim",
      method: "POST",
      headers: headers
    )
  }

  static func probeClaimStatus(endpoint: ServerEndpoint) async throws -> ClaimStatus {
    do {
      return try await getClaimStatus(endpoint: endpoint)
    } catch {
      // Servers too old for the claim endpoint still prove themselves via the
      // anonymous client-settings list; reachable means plain login mode.
      try await validate(endpoint: endpoint)
      return ClaimStatus(isClaimed: true)
    }
  }

  static func testCredentials(
    endpoint: ServerEndpoint, authToken: String, authMethod: AuthenticationMethod = .basicAuth
  ) async throws -> User {
    // Stateless check
    logger.info("📡 Testing credentials for \(endpoint.normalizedURL)")
    let user: User = try await apiClient.performLoginTemporary(
      endpoint: endpoint,
      path: "/api/v2/users/me",
      method: "GET",
      authToken: authToken,
      authMethod: authMethod
    )
    logger.info("✅ Credentials validation successful")
    return user
  }

  static func getCurrentUser(timeout: TimeInterval? = nil) async throws -> User {
    return try await apiClient.request(
      path: "/api/v2/users/me",
      bypassOfflineCheck: true,
      timeout: timeout,
      category: .auth
    )
  }

  static func getAuthenticationActivity(page: Int = 0, size: Int = 20) async throws -> Page<
    AuthenticationActivity
  > {
    let queryItems = [
      URLQueryItem(name: "page", value: "\(page)"),
      URLQueryItem(name: "size", value: "\(size)"),
    ]
    return try await apiClient.request(
      path: "/api/v2/users/me/authentication-activity",
      queryItems: queryItems,
      category: .general
    )
  }

  static func getLatestAuthenticationActivity(apiKey: ApiKey) async throws -> AuthenticationActivity {
    let queryItems = [URLQueryItem(name: "apikey_id", value: apiKey.id)]
    return try await apiClient.request(
      path: "/api/v2/users/\(apiKey.userId)/authentication-activity/latest",
      queryItems: queryItems,
      category: .general
    )
  }

  static func getApiKeys() async throws -> [ApiKey] {
    return try await apiClient.request(
      path: "/api/v2/users/me/api-keys",
      category: .general
    )
  }

  static func createApiKey(comment: String) async throws -> ApiKey {
    let request = ApiKeyRequest(comment: comment)
    let body = try JSONEncoder().encode(request)
    return try await apiClient.request(
      path: "/api/v2/users/me/api-keys",
      method: "POST",
      body: body,
      category: .general
    )
  }

  /// Create an API key with explicit credentials, without touching the shared
  /// session — for a server that is being added or edited, while the current
  /// credentials may belong to another one.
  static func createApiKey(
    endpoint: ServerEndpoint, authToken: String, comment: String
  ) async throws -> ApiKey {
    let body = try JSONEncoder().encode(ApiKeyRequest(comment: comment))
    return try await apiClient.performLoginTemporary(
      endpoint: endpoint,
      path: "/api/v2/users/me/api-keys",
      method: "POST",
      authToken: authToken,
      body: body
    )
  }

  static func deleteApiKey(id: String) async throws {
    let _: EmptyResponse = try await apiClient.request(
      path: "/api/v2/users/me/api-keys/\(id)",
      method: "DELETE",
      category: .general
    )
  }

  /// Best-effort revoke of other keys carrying this device's deterministic
  /// comment, authenticated with the freshly created key: the key list only
  /// returns redacted values, so a re-login/re-save cannot reuse an existing
  /// key and would otherwise accumulate dead duplicates on the account.
  static func deleteStaleAppManagedKeys(
    endpoint: ServerEndpoint, authToken: String, comment: String, keeping keptId: String
  ) async {
    do {
      let keys: [ApiKey] = try await apiClient.performLoginTemporary(
        endpoint: endpoint,
        path: "/api/v2/users/me/api-keys",
        authToken: authToken,
        authMethod: .apiKey
      )
      for key in keys where key.comment == comment && key.id != keptId {
        let _: EmptyResponse? = try? await apiClient.performLoginTemporary(
          endpoint: endpoint,
          path: "/api/v2/users/me/api-keys/\(key.id)",
          method: "DELETE",
          authToken: authToken,
          authMethod: .apiKey
        )
      }
    } catch {
      logger.warning(
        "⚠️ Stale API key cleanup failed for \(endpoint.normalizedURL): \(error.diagnosticDescription)")
    }
  }

  static func updatePassword(userId: String, password: String) async throws {
    let body = try JSONEncoder().encode(["password": password])
    let _: EmptyResponse = try await apiClient.request(
      path: "/api/v2/users/\(userId)/password",
      method: "PATCH",
      body: body,
      category: .general
    )
  }
}
