//
// AuthViewModel.swift
//
//

import Foundation
import SwiftUI

@MainActor
@Observable
class AuthViewModel {
  private let logger = AppLogger(.auth)

  enum BootstrapState: Equatable {
    case requiresValidation
    case validating
    case ready
  }

  var isLoading = false
  var isSwitching = false
  var switchingInstanceId: String?
  private(set) var bootstrapState: BootstrapState
  /// Whether the server caused the last logout. The welcome page says so, because
  /// an alert gets lost when a reader or a sheet closes at the same moment.
  private(set) var credentialsWereRefused = false

  init() {
    // Quitting in the middle of a server switch leaves a login without a server.
    if AppConfig.current.instanceId.isEmpty {
      AppConfig.isLoggedIn = false
    }
    bootstrapState = AppConfig.isLoggedIn ? .requiresValidation : .ready
  }

  func login(
    username: String,
    password: String,
    endpoint: ServerEndpoint,
    displayName: String? = nil,
    autoCreateApiKey: Bool
  ) async throws {
    isLoading = true
    defer { isLoading = false }

    // Validate authentication using temporary request
    let result = try await AuthService.login(
      username: username, password: password, endpoint: endpoint, timeout: AppConfig.authTimeout)

    // When enabled, prefer an auto-created API key over storing the password
    // credential: it never expires and works for background downloads without
    // relying on shared cookies. Falls back to password auth when the server
    // cannot create keys.
    var authToken = result.authToken
    var authMethod = AuthenticationMethod.basicAuth
    var apiKeyId: String?
    var sessionToken = result.sessionToken
    if autoCreateApiKey,
      let credential = await createApiKeyCredential(
        endpoint: endpoint, username: username, authToken: result.authToken)
    {
      authToken = credential.apiKey.key
      authMethod = .apiKey
      apiKeyId = credential.apiKey.id
      sessionToken = credential.sessionToken
    }

    // Apply login configuration
    try await applyLoginConfiguration(
      endpoint: endpoint,
      username: username,
      authToken: authToken,
      authMethod: authMethod,
      apiKeyId: apiKeyId,
      user: result.user,
      sessionToken: sessionToken,
      displayName: displayName,
      shouldPersistInstance: true,
      successMessage: String(localized: "Logged in successfully")
    )
  }

  /// Create and verify an API key with the credentials that just signed in,
  /// since the current ones still belong to the previous server or library.
  /// Returns nil (and keeps the caller on password auth) when key creation or
  /// verification fails, e.g. on older servers.
  private func createApiKeyCredential(
    endpoint: ServerEndpoint, username: String, authToken: String
  ) async -> (apiKey: ApiKey, sessionToken: String)? {
    do {
      let comment = ApiKey.appManagedComment(deviceName: PlatformHelper.deviceName)
      let database = try await DatabaseOperator.database()
      let instanceId = try await database.fetchInstanceId(
        serverURL: endpoint.normalizedURL, username: username)
      let apiKey = try await AuthService.replaceAppManagedApiKey(
        endpoint: endpoint,
        authToken: authToken,
        comment: comment,
        keeping: try await database.fetchApiKeyIds(excluding: instanceId)
      )
      // Replace the password-established session with an API-key-established
      // one; this also verifies the key authenticates. Requests carrying
      // both X-Auth-Token and X-API-Key only skip server-side API key
      // re-authentication when the session itself holds an
      // ApiKeyAuthenticationToken; riding the password session would
      // re-authenticate every request and flood the authentication activity
      // log.
      let session = try await AuthService.establishSession(
        endpoint: endpoint,
        authToken: apiKey.key,
        authMethod: .apiKey
      )
      logger.info("🔑 Created API key credential for \(endpoint.normalizedURL)")
      return (apiKey, session.sessionToken)
    } catch {
      logger.warning(
        "⚠️ API key creation failed, keeping password authentication for \(endpoint.normalizedURL): \(error.diagnosticDescription)"
      )
      return nil
    }
  }

  func loginWithAPIKey(
    apiKey: String,
    endpoint: ServerEndpoint,
    displayName: String? = nil
  ) async throws {
    isLoading = true
    defer { isLoading = false }

    // Validate authentication using API Key
    let result = try await AuthService.loginWithAPIKey(
      apiKey: apiKey, endpoint: endpoint, timeout: AppConfig.authTimeout)

    // Apply login configuration
    try await applyLoginConfiguration(
      endpoint: endpoint,
      username: result.user.email,
      authToken: result.apiKey,
      authMethod: .apiKey,
      user: result.user,
      sessionToken: result.sessionToken,
      displayName: displayName,
      shouldPersistInstance: true,
      successMessage: String(localized: "Logged in successfully")
    )
  }

  func logout(clearCurrent: Bool = false, credentialsRefused: Bool = false) {
    credentialsWereRefused = credentialsRefused
    LocalDeviceAuthenticationService.shared.clearProtectedAccess()
    InstanceLifecycleCoordinator.shared.deactivate()
    let outgoing = AppConfig.current
    let libraryIds = AppConfig.dashboard.libraryIds
    AppConfig.isLoggedIn = false
    AppConfig.clearAuthData(clearCurrent: clearCurrent)
    // Everything still running for this server is cancelled and can no longer
    // store or report anything.
    APIClient.shared.endSession()
    bootstrapState = .requiresValidation

    Task {
      if !outgoing.isLocal, !outgoing.instanceId.isEmpty {
        await OfflineManager.shared.suspendForInstanceSwitch(from: outgoing.instanceId)
      }
      await DashboardLibrarySelectionStore.persistSelection(libraryIds, instanceId: outgoing.instanceId)
      await AuthService.sendLogout(for: outgoing)
    }
  }

  /// Load current user from server.
  /// Returns true if server is reachable, false if offline/unreachable.
  /// 401 errors trigger logout.
  func loadCurrentUser(timeout: TimeInterval? = nil) async -> Bool {
    // A switch clears the instance until its target signs in; probing then
    // would reach the outgoing server without credentials.
    guard !isSwitching, !AppConfig.current.instanceId.isEmpty else { return false }
    if AppConfig.current.isLocal {
      markSessionReady()
      return true
    }
    let attemptedInstanceId = AppConfig.current.instanceId
    isLoading = true
    bootstrapState = .validating
    defer { isLoading = false }
    // Alongside the user request, so kmrs-private features are known before
    // the first screen asks for them.
    async let profileRefresh: Void = ServerProfileService.refresh(instanceId: attemptedInstanceId)
    let attemptedSession = APIClient.shared.session
    do {
      let effectiveTimeout = timeout ?? AppConfig.authTimeout
      let user = try await AuthService.getCurrentUser(timeout: effectiveTimeout)
      guard isValidatingCurrentInstance(attemptedInstanceId) else { return false }
      var current = AppConfig.current
      current.updateMetadata(from: user)
      AppConfig.current = current
      await profileRefresh
      guard isValidatingCurrentInstance(attemptedInstanceId) else { return false }
      bootstrapState = .ready
      return true
    } catch {
      guard isValidatingCurrentInstance(attemptedInstanceId) else { return false }
      if attemptedSession.latest !== attemptedSession {
        // The instance moved to another address while this request was in flight, e.g.
        // because `APIClient.handleNetworkError` failed over; validate the new route.
        return await loadCurrentUser(timeout: timeout)
      }
      if let apiError = error as? APIError {
        switch apiError {
        case .unauthorized:
          // 401: logout
          logout(credentialsRefused: true)
          return true  // Server is reachable, just not authorized
        case .networkError:
          if await ServerEndpointSwitchService.shared.attemptFailover() {
            await profileRefresh
            guard isValidatingCurrentInstance(attemptedInstanceId) else { return false }
            bootstrapState = .ready
            return true
          }
          // Server unreachable
          bootstrapState = .ready
          return false
        default:
          // Other API errors - server is reachable
          bootstrapState = .ready
          ErrorManager.shared.alert(error: error)
          return true
        }
      }
      // Non-API errors (likely network issues)
      bootstrapState = .ready
      return false
    }
  }

  /// Whether there is an instance to load from. A switch and a logout unload the
  /// library selection while signed-in screens still observe it.
  var hasSettledInstance: Bool {
    AppConfig.isLoggedIn && !isSwitching
  }

  /// Whether a `loadCurrentUser` result still belongs to the active, settled instance.
  /// Otherwise its `false` says nothing about whether the server is reachable.
  func isValidatingCurrentInstance(_ instanceId: String) -> Bool {
    hasSettledInstance && AppConfig.current.instanceId == instanceId
  }

  /// Marks a server-less session ready without a user/profile round-trip.
  func markSessionReady() {
    bootstrapState = .ready
  }

  /// User explicitly opted into offline mode: drop pending dashboard
  /// auto-refreshes, persist the manual flag (no automatic recovery), and
  /// disconnect SSE. Reconnecting stays an explicit user action.
  func enterOfflineMode() {
    guard !AppConfig.current.isLocal else { return }
    DashboardRefreshCoordinator.shared.cancelPendingAutoRefresh(clearDeferred: true)
    AppConfig.enterManualOfflineMode()
    Task {
      await SSEService.shared.disconnect(notify: false)
    }
  }

  /// Manual exit from offline mode: probe the server first, and stay offline
  /// when it does not answer — a failed retry keeps the current offline
  /// classification (manual or auto) instead of reclassifying.
  func reconnect() async -> Bool {
    await InstanceLifecycleCoordinator.shared.reconnect(using: self)
  }

  func switchEndpoint(_ endpoint: ServerEndpoint, of instance: ServerDisplayItem) async -> Bool {
    if instance.instanceId == AppConfig.current.instanceId {
      return await ServerEndpointSwitchService.shared.switchEndpoint(endpoint, for: instance)
    }
    return await switchTo(instance: instance, preferredEndpoint: endpoint)
  }

  func switchTo(
    instance: ServerDisplayItem,
    preferredEndpoint: ServerEndpoint? = nil,
    policy: InstanceSwitchPolicy = .interactive
  ) async -> Bool {
    if instance.instanceId == LocalInstance.instanceId {
      return await switchToLocalInstance(instance: instance, policy: policy)
    }
    if instance.protected {
      let authenticated = await LocalDeviceAuthenticationService.shared.authenticateProtectedAccess(
        reason: String(localized: "Authenticate to switch to this protected server.")
      )
      guard authenticated else { return false }
    }

    isSwitching = true
    switchingInstanceId = instance.instanceId
    ServerEndpointSwitchService.shared.beginInstanceSwitch()
    defer {
      ServerEndpointSwitchService.shared.endInstanceSwitch()
      isSwitching = false
      switchingInstanceId = nil
    }

    // Ensure current session is logged out before switching to a new instance when sharing a single session
    await DashboardLibrarySelectionStore.persistCurrentSelection()
    let outgoing = AppConfig.current
    if outgoing.instanceId != instance.instanceId {
      await OfflineManager.shared.suspendForInstanceSwitch(from: outgoing.instanceId)
    }
    // Clear the outgoing server's published state and end its session before
    // awaiting anything: its in-flight requests are cancelled, and nothing can
    // lazily reopen a session for it. A refused switch restores a fresh session.
    AppConfig.clearAuthData()
    APIClient.shared.endSession()
    if !outgoing.isLocal {
      await AuthService.sendLogout(for: outgoing)
    }
    // Keeps the event cursor: a refused switch comes back to this server.
    await SSEService.shared.disconnect(notify: false)

    // Establish stateful session before switching
    var targetEndpoint = preferredEndpoint ?? instance.activeEndpoint
    do {
      let validated: (user: User, sessionToken: String)
      do {
        validated = try await AuthService.establishSession(
          endpoint: targetEndpoint,
          authToken: instance.authToken,
          authMethod: instance.authMethod,
          timeout: policy.timeout,
          maxRetryCount: policy.maxRetryCount
        )
      } catch let apiError as APIError {
        guard case .networkError = apiError,
          policy.triesAlternateEndpoints,
          let alternate = await ServerEndpointSwitchService.firstReachableAlternate(
            for: instance, excluding: targetEndpoint.normalizedURL)
        else {
          throw apiError
        }
        targetEndpoint = alternate
        validated = try await AuthService.establishSession(
          endpoint: targetEndpoint,
          authToken: instance.authToken,
          authMethod: instance.authMethod,
          timeout: policy.timeout,
          maxRetryCount: policy.maxRetryCount
        )
      }

      if targetEndpoint.normalizedURL != instance.activeEndpoint.normalizedURL,
        let database = await DatabaseOperator.databaseIfConfigured()
      {
        try? await database.updateInstanceActiveEndpoint(
          instanceId: instance.instanceId, serverURL: targetEndpoint.normalizedURL)
      }

      // Apply switch configuration
      try await applyLoginConfiguration(
        endpoint: targetEndpoint,
        username: instance.username,
        authToken: instance.authToken,
        authMethod: instance.authMethod,
        user: validated.user,
        sessionToken: validated.sessionToken,
        displayName: instance.displayName,
        instanceId: instance.instanceId,
        shouldPersistInstance: false,
        protected: instance.protected,
        successMessage: policy.isQuiet ? nil : String(localized: "Switched to \(instance.name)")
      )

      return true
    } catch let apiError as APIError {
      // Check if this is a network error - switch to offline mode
      if case .networkError = apiError {
        // Set up the instance config without full login
        var offlineCurrent = Current(
          serverDisplayName: instance.displayName,
          authToken: instance.authToken,
          authMethod: instance.authMethod,
          username: instance.username,
          isAdmin: false,
          instanceId: instance.instanceId,
          protected: instance.protected
        )
        offlineCurrent.setRoute(to: instance.activeEndpoint)
        AppConfig.current = offlineCurrent
        APIClient.shared.endSession()

        AppConfig.isLoggedIn = true
        // Enter offline mode before any suspension so activation never observes an
        // unreachable target as online with empty roles.
        AppConfig.enterAutoOfflineMode()

        await DashboardLibrarySelectionStore.loadSelection(for: instance.instanceId)

        await SSEService.shared.disconnect(resettingCursor: true)

        // We cannot load the user object offline, but isLoggedIn=true allows entry
        var current = AppConfig.current
        current.clearUserMetadata()
        AppConfig.current = current
        bootstrapState = .ready
        if instance.protected {
          ExternalContentSurfaceService.clearAll()
        }

        if !policy.isQuiet {
          ErrorManager.shared.notify(
            message: String(localized: "Server unreachable, switched to offline mode")
          )
        }
        return true
      }

      // Non-network errors: show alert and fail. An automatic switch leaves its server either way.
      if !policy.isQuiet {
        await failInteractiveSwitch(restoring: outgoing, error: apiError)
      }
      return false
    } catch {
      if !policy.isQuiet {
        await failInteractiveSwitch(restoring: outgoing, error: error)
      }
      return false
    }
  }

  private func failInteractiveSwitch(restoring outgoing: Current, error: Error) async {
    isSwitching = false
    switchingInstanceId = nil
    await restoreOutgoingInstance(outgoing)
    ErrorManager.shared.alert(error: error)
  }

  /// Puts back the server that an interactive switch left when its target refuses
  /// the sign-in. The switch ended its session, so the next request opens a new one.
  /// The gate kept this server unlocked, so resume its lifecycle here: a fast
  /// failure can coalesce the empty id away before `ContentView` observes it.
  private func restoreOutgoingInstance(_ outgoing: Current) async {
    guard AppConfig.isLoggedIn, AppConfig.current.instanceId.isEmpty, !outgoing.instanceId.isEmpty
    else { return }
    var restored = outgoing
    restored.sessionToken = ""
    AppConfig.current = restored
    APIClient.shared.endSession()
    await InstanceLifecycleCoordinator.shared.activate(authViewModel: self)
    if AppConfig.connectionState.allowsAutomaticRecovery {
      OfflineRecoveryService.shared.wakeNow()
    }
  }

  private func switchToLocalInstance(
    instance: ServerDisplayItem,
    policy: InstanceSwitchPolicy
  ) async -> Bool {
    isSwitching = true
    switchingInstanceId = instance.instanceId
    ServerEndpointSwitchService.shared.beginInstanceSwitch()
    defer {
      ServerEndpointSwitchService.shared.endInstanceSwitch()
      isSwitching = false
      switchingInstanceId = nil
    }

    await DashboardLibrarySelectionStore.persistCurrentSelection()
    let outgoingInstanceId = AppConfig.current.instanceId
    if outgoingInstanceId != LocalInstance.instanceId {
      await OfflineManager.shared.suspendForInstanceSwitch(from: outgoingInstanceId)
    }
    let outgoing = AppConfig.current
    AppConfig.clearAuthData()
    APIClient.shared.endSession()
    if !outgoing.isLocal {
      await AuthService.sendLogout(for: outgoing)
    }
    await SSEService.shared.disconnect(notify: false, resettingCursor: true)

    AppConfig.current = Current(
      serverURL: "",
      serverDisplayName: instance.displayName,
      authToken: "",
      authMethod: .basicAuth,
      username: "",
      isAdmin: false,
      instanceId: LocalInstance.instanceId
    )
    AppConfig.isLoggedIn = true

    await DashboardLibrarySelectionStore.loadSelection(for: LocalInstance.instanceId)
    bootstrapState = .ready
    if !policy.isQuiet {
      ErrorManager.shared.notify(message: String(localized: "Switched to \(instance.name)"))
    }
    return true
  }

  private func applyLoginConfiguration(
    endpoint: ServerEndpoint,
    username: String,
    authToken: String,
    authMethod: AuthenticationMethod,
    apiKeyId: String? = nil,
    user: User,
    sessionToken: String,
    displayName: String?,
    instanceId: String? = nil,
    shouldPersistInstance: Bool,
    protected: Bool = false,
    successMessage: String?
  ) async throws {
    // Update AppConfig only after validation succeeds
    await SSEService.shared.disconnect(notify: false, resettingCursor: true)
    await DashboardLibrarySelectionStore.persistCurrentSelection()

    let finalInstanceId: String
    let finalDisplayName: String
    let finalProtected: Bool

    // Persist instance if this is a new login
    if shouldPersistInstance {
      let instanceSummary = try await DatabaseOperator.database().upsertInstance(
        endpoint: endpoint,
        username: username,
        authToken: authToken,
        isAdmin: user.isAdmin,
        authMethod: authMethod,
        apiKeyId: apiKeyId,
        displayName: displayName
      )
      finalInstanceId = instanceSummary.id.uuidString
      finalDisplayName = instanceSummary.displayName
      finalProtected = instanceSummary.protected
    } else {
      finalInstanceId = instanceId ?? AppConfig.current.instanceId
      finalDisplayName = displayName ?? ""
      finalProtected = protected
    }

    // A direct login (Add Another Server, or signing in after logout) bypasses
    // switchTo: finish suspending any leftover downloads before publishing, so they
    // cannot block the incoming queue.
    let outgoingInstanceId = AppConfig.current.instanceId
    if outgoingInstanceId != finalInstanceId {
      await OfflineManager.shared.suspendForInstanceSwitch(from: outgoingInstanceId)
    }

    // Publish the new server in one write, with the account's roles and only
    // the session token its own login returned. Activation starts as soon as
    // this lands and reads the roles. Without a token every request would go out
    // session-less, forcing full server-side re-authentication (one
    // authentication activity row per request for API key requests).
    var newCurrent = Current(
      serverDisplayName: finalDisplayName,
      authToken: authToken,
      authMethod: authMethod,
      username: user.email,
      isAdmin: user.isAdmin,
      instanceId: finalInstanceId,
      sessionToken: sessionToken,
      protected: finalProtected
    )
    newCurrent.updateMetadata(from: user)
    newCurrent.setRoute(to: endpoint)
    AppConfig.current = newCurrent
    APIClient.shared.endSession()

    AppConfig.isLoggedIn = true

    // Reset offline mode on successful login/switch
    if AppConfig.isOffline {
      AppConfig.exitOfflineMode()
    }

    // Re-logging into the same account keeps its identity (so no activation runs) but
    // ended the session its preparations were bound to; restart the queue explicitly.
    if outgoingInstanceId == finalInstanceId {
      OfflineManager.shared.triggerSync(instanceId: finalInstanceId, restart: true)
    }

    await DashboardLibrarySelectionStore.loadSelection(for: finalInstanceId)

    await ServerProfileService.refresh(instanceId: finalInstanceId)

    // Load libraries
    await LibraryManager.shared.loadLibraries()

    // Show success message
    if let successMessage {
      ErrorManager.shared.notify(message: successMessage)
    }
    bootstrapState = .ready

    // Reconnect SSE with new instance if enabled
    await SSEService.shared.disconnect()
    await SSEService.shared.connect()

    ExternalContentSurfaceService.updateAfterSelectingInstance(
      instanceId: finalInstanceId,
      protected: finalProtected
    )
  }

  func updatePassword(password: String) async throws {
    let userId = AppConfig.current.userId
    guard !userId.isEmpty else { return }
    try await AuthService.updatePassword(userId: userId, password: password)
  }
}
