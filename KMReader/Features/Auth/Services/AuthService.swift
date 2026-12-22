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
    serverURL: String,
    customHeaders: [CustomHTTPHeader] = [],
    rememberMe: Bool = true,
    timeout: TimeInterval? = nil
  )
    async throws -> (user: User, authToken: String)
  {
    // Create basic auth token
    let credentials = "\(username):\(password)"
    guard let credentialsData = credentials.data(using: .utf8) else {
      throw APIError.invalidURL
    }
    let base64Credentials = credentialsData.base64EncodedString()

    // 1. Validate server connection (unauthenticated)
    _ = try await validate(serverURL: serverURL, customHeaders: customHeaders)

    // 2. Perform stateful login to establish session cookies
    logger.info("🔐 Establishing session for \(username) at \(serverURL)")
    let user = try await establishSession(
      serverURL: serverURL, authToken: base64Credentials, authMethod: .basicAuth,
      customHeaders: customHeaders, rememberMe: rememberMe, timeout: timeout)

    logger.info("✅ Session established for \(username)")
    return (user: user, authToken: base64Credentials)
  }

  static func loginWithAPIKey(
    apiKey: String,
    serverURL: String,
    customHeaders: [CustomHTTPHeader] = [],
    rememberMe: Bool = true,
    timeout: TimeInterval? = nil
  )
    async throws -> (user: User, apiKey: String)
  {
    // 1. Validate server connection (unauthenticated)
    _ = try await validate(serverURL: serverURL, customHeaders: customHeaders)

    // 2. Perform stateful login to establish session cookies
    logger.info("🔐 Establishing session with API Key at \(serverURL)")
    let user = try await establishSession(
      serverURL: serverURL, authToken: apiKey, authMethod: .apiKey,
      customHeaders: customHeaders, rememberMe: rememberMe,
      timeout: timeout)

    logger.info("✅ Session established with API Key")
    return (user: user, apiKey: apiKey)
  }

  static func establishSession(
    serverURL: String, authToken: String, authMethod: AuthenticationMethod = .basicAuth,
    customHeaders: [CustomHTTPHeader] = [],
    rememberMe: Bool = true, timeout: TimeInterval? = nil, maxRetryCount: Int? = nil
  ) async throws
    -> User
  {
    let queryItems = [URLQueryItem(name: "remember-me", value: rememberMe ? "true" : "false")]

    // Use X-Auth-Token to explicitly request a session ID in the response
    let headers = ["X-Auth-Token": ""]

    // Explicitly set the server URL in AppConfig so apiClient.request uses the correct base.
    // The address's custom headers ride along so follow-up requests made
    // during login (API key creation, profile refresh) carry them too.
    // Restore both on failure so a failed attempt (e.g. adding a second server
    // with wrong credentials) leaves the active route untouched.
    let previousServerURL = AppConfig.current.serverURL
    let previousCustomHeaders = AppConfig.current.customHeaders
    let normalizedTargetURL = Current.normalizeServerURL(serverURL)
    AppConfig.current.serverURL = normalizedTargetURL
    AppConfig.current.customHeaders = CustomHTTPHeader.normalized(customHeaders)

    do {
      return try await apiClient.performLogin(
        serverURL: serverURL,
        path: "/api/v2/users/me",
        method: "GET",
        authToken: authToken,
        authMethod: authMethod,
        queryItems: queryItems,
        headers: headers,
        customHeaders: customHeaders,
        timeout: timeout,
        maxRetryCount: maxRetryCount
      )
    } catch {
      if AppConfig.current.serverURL == normalizedTargetURL {
        AppConfig.current.serverURL = previousServerURL
        AppConfig.current.customHeaders = previousCustomHeaders
      }
      throw error
    }
  }

  @concurrent
  static func logout(clearCurrent: Bool = false) async throws {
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

    // Clear local data
    apiClient.setAuthToken("")
    await AppConfig.clearAuthData(clearCurrent: clearCurrent)
  }

  static func validate(
    serverURL: String, customHeaders: [CustomHTTPHeader] = []
  ) async throws {
    // Validate server connection using unauthenticated request
    // /api/v1/client-settings/global/list allows unauthenticated access
    logger.info("📡 Testing connection to \(serverURL)")

    // Use ephemeral session to avoid any side effects
    let _: [String: ClientSettingDto] = try await apiClient.performLoginTemporary(
      serverURL: serverURL,
      path: "/api/v1/client-settings/global/list",
      method: "GET",
      customHeaders: customHeaders
    )
    logger.info("✅ Server connection successful")
  }

  static func getClaimStatus(
    serverURL: String, customHeaders: [CustomHTTPHeader] = []
  ) async throws -> ClaimStatus {
    try await apiClient.performLoginTemporary(
      serverURL: serverURL,
      path: "/api/v1/claim",
      method: "GET",
      customHeaders: customHeaders
    )
  }

  // Komga passes the initial admin credentials as headers, not a body
  static func claimServer(
    serverURL: String, email: String, password: String,
    customHeaders: [CustomHTTPHeader] = []
  ) async throws -> User {
    let headers = ["X-Komga-Email": email, "X-Komga-Password": password]
    return try await apiClient.performLoginTemporary(
      serverURL: serverURL,
      path: "/api/v1/claim",
      method: "POST",
      headers: headers,
      customHeaders: customHeaders
    )
  }

  static func probeClaimStatus(
    serverURL: String, customHeaders: [CustomHTTPHeader] = []
  ) async throws -> ClaimStatus {
    do {
      return try await getClaimStatus(serverURL: serverURL, customHeaders: customHeaders)
    } catch {
      // Servers too old for the claim endpoint still prove themselves via the
      // anonymous client-settings list; reachable means plain login mode.
      try await validate(serverURL: serverURL, customHeaders: customHeaders)
      return ClaimStatus(isClaimed: true)
    }
  }

  static func testCredentials(
    serverURL: String, authToken: String, authMethod: AuthenticationMethod = .basicAuth,
    customHeaders: [CustomHTTPHeader] = []
  ) async throws -> User {
    // Stateless check
    logger.info("📡 Testing credentials for \(serverURL)")
    let user: User = try await apiClient.performLoginTemporary(
      serverURL: serverURL,
      path: "/api/v2/users/me",
      method: "GET",
      authToken: authToken,
      authMethod: authMethod,
      customHeaders: customHeaders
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
  /// session — for saving edited credentials of a server that is not logged in.
  static func createApiKey(
    serverURL: String, authToken: String, comment: String,
    customHeaders: [CustomHTTPHeader] = []
  ) async throws
    -> ApiKey
  {
    let body = try JSONEncoder().encode(ApiKeyRequest(comment: comment))
    return try await apiClient.requestTemporary(
      serverURL: serverURL,
      path: "/api/v2/users/me/api-keys",
      method: "POST",
      authToken: authToken,
      body: body,
      customHeaders: customHeaders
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
    serverURL: String, authToken: String, comment: String, keeping keptId: String,
    customHeaders: [CustomHTTPHeader] = []
  ) async {
    do {
      let keys: [ApiKey] = try await apiClient.performLoginTemporary(
        serverURL: serverURL,
        path: "/api/v2/users/me/api-keys",
        authToken: authToken,
        authMethod: .apiKey,
        customHeaders: customHeaders
      )
      for key in keys where key.comment == comment && key.id != keptId {
        let _: EmptyResponse? = try? await apiClient.performLoginTemporary(
          serverURL: serverURL,
          path: "/api/v2/users/me/api-keys/\(key.id)",
          method: "DELETE",
          authToken: authToken,
          authMethod: .apiKey,
          customHeaders: customHeaders
        )
      }
    } catch {
      logger.warning(
        "⚠️ Stale API key cleanup failed for \(serverURL): \(error.diagnosticDescription)")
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
