//
// InstanceSession.swift
//
//

import Foundation
import os

/// One active session with one server instance.
///
/// Created from `AppConfig.current` when an instance becomes active and
/// invalidated once when it is left (logout, server switch, credential
/// change). Every request it runs uses its own `URLSession` and captured
/// route, so invalidating cancels what is in flight, any request started
/// afterwards fails before it is sent, and nothing can be sent to,
/// authenticated as, or recorded for the next server on behalf of this one.
///
/// When the same instance moves to another address, a successor takes over:
/// requests in flight are cancelled, but work that captured this session goes on.
nonisolated final class InstanceSession: Sendable {
  /// The active instance's session. One-shot callers use this implicitly;
  /// multi-step work captures it once so leaving the server ends the flow.
  static var current: InstanceSession { APIClient.shared.session }

  /// Route and credentials captured when the session started. The session
  /// token lives in `State` because the server refreshes it mid-session.
  struct Route: Equatable, Sendable {
    let serverURL: String
    let customHeaders: [CustomHTTPHeader]
    let authMethod: AuthenticationMethod
    let authToken: String

    init(_ current: Current) {
      self.serverURL = current.serverURL
      self.customHeaders = current.customHeaders
      self.authMethod = current.authMethod
      self.authToken = current.authToken
    }

    var endpoint: ServerEndpoint {
      ServerEndpoint(url: serverURL, customHeaders: customHeaders)
    }
  }

  /// Coalesces concurrent 401 re-logins within this session.
  actor ReLoginCoordinator {
    private var task: Task<(Data, HTTPURLResponse), Error>?

    func run(
      _ perform: @Sendable @escaping () async throws -> (Data, HTTPURLResponse)
    ) async throws -> (Data, HTTPURLResponse) {
      if let task { return try await task.value }
      let task = Task {
        defer { self.task = nil }
        return try await perform()
      }
      self.task = task
      return try await task.value
    }
  }

  /// Counts consecutive connectivity failures for auto-offline within this session.
  actor FailureTracker {
    private var consecutiveFailures = 0

    func recordSuccess() {
      consecutiveFailures = 0
    }

    func shouldSwitchOffline(isAuth: Bool) -> Bool {
      consecutiveFailures += 1
      return consecutiveFailures >= (isAuth ? 1 : 3)
    }
  }

  /// Coalesces concurrent liveness probes within this session and briefly reuses a
  /// negative verdict, so a burst of failures costs at most one probe instead of one
  /// per item. A positive verdict is never cached: the server may stop right after it,
  /// so it only answers callers whose failure happened before that probe started.
  actor LivenessProbe {
    private var inFlight: (startedAt: ContinuousClock.Instant, task: Task<Bool, Never>)?
    private var lastNegativeAt: ContinuousClock.Instant?

    /// Pass `failedAt` as when the failure being confirmed occurred, and
    /// `negativeCacheDuration: .zero` to ignore a stored negative verdict while still
    /// sharing the probe already in flight.
    func run(
      failedAt: ContinuousClock.Instant,
      negativeCacheDuration: Duration,
      _ perform: @Sendable @escaping () async -> Bool
    ) async -> Bool {
      if let lastNegativeAt, ContinuousClock.now - lastNegativeAt < negativeCacheDuration {
        return false
      }
      // Never supersede a running probe: staggered failures share it, so they can neither
      // fan out into one probe each nor keep the negative cache from ever being filled.
      if let inFlight {
        let isAnswering = await inFlight.task.value
        guard isAnswering else { return false }
        if inFlight.startedAt >= failedAt { return true }
        return await run(
          failedAt: failedAt,
          negativeCacheDuration: negativeCacheDuration,
          perform
        )
      }
      let startedAt = ContinuousClock.now
      let task = Task {
        defer { self.inFlight = nil }
        let isAnswering = await perform()
        self.lastNegativeAt = isAnswering ? nil : .now
        return isAnswering
      }
      inFlight = (startedAt, task)
      return await task.value
    }
  }

  let instanceId: String
  let route: Route
  let urlSession: URLSession
  let reLoginCoordinator = ReLoginCoordinator()
  let failureTracker = FailureTracker()
  let livenessProbe = LivenessProbe()

  var isLocal: Bool { instanceId == LocalInstance.instanceId }

  private struct State {
    var isInvalidated = false
    /// The session that took over when the instance moved to another address.
    var successor: InstanceSession?
    var sessionToken: String
    /// Short-lived sessions derived for streaming progress and file downloads.
    var auxiliarySessions: [ObjectIdentifier: URLSession] = [:]
  }

  private let state: OSAllocatedUnfairLock<State>

  init(current: Current, configuration: URLSessionConfiguration, delegate: URLSessionDelegate?) {
    self.instanceId = current.instanceId
    self.route = Route(current)
    self.state = OSAllocatedUnfairLock(initialState: State(sessionToken: current.sessionToken))
    self.urlSession = URLSession(configuration: configuration, delegate: delegate, delegateQueue: nil)
  }

  /// Follows the successor chain, reading each node's invalidation flag and
  /// successor in one lock acquisition so a concurrent `moveSession()` can't
  /// split them and report an active session as ended.
  private var resolved: (session: InstanceSession, isInvalidated: Bool) {
    var session = self
    while true {
      let (isInvalidated, successor) = session.state.withLock { ($0.isInvalidated, $0.successor) }
      guard isInvalidated, let successor else { return (session, isInvalidated) }
      session = successor
    }
  }

  /// The session that runs this one's further requests: itself, unless the
  /// instance moved to another address in the meantime.
  var latest: InstanceSession {
    resolved.session
  }

  /// Whether this session's instance is still signed in, on whatever address.
  var isActive: Bool {
    !instanceId.isEmpty && !resolved.isInvalidated
  }

  func requireActive() throws {
    guard isActive else { throw CancellationError() }
  }

  /// Resolves the session to run on and checks it is active in one step, so work
  /// that captured an earlier session keeps going across an address change.
  func requireLatestActive() throws -> InstanceSession {
    let (session, isInvalidated) = resolved
    guard !instanceId.isEmpty, !isInvalidated else { throw CancellationError() }
    return session
  }

  /// Cancels everything in flight and starts no further request here. Without a
  /// `successor` the instance was left, so everything that captured this session ends.
  func invalidate(successor: InstanceSession? = nil) {
    let auxiliaries: [URLSession]? = state.withLock { state in
      guard !state.isInvalidated else { return nil }
      state.isInvalidated = true
      state.successor = successor
      let sessions = Array(state.auxiliarySessions.values)
      state.auxiliarySessions.removeAll()
      return sessions
    }
    guard let auxiliaries else { return }
    urlSession.invalidateAndCancel()
    for session in auxiliaries {
      session.invalidateAndCancel()
    }
  }

  /// Creates a task in `session`, which is `urlSession` or an auxiliary session.
  /// Holds the lock `invalidate()` takes first: creating a task in an invalidated
  /// `URLSession` raises an exception, so a late one fails like a cancelled one.
  func makeTask<T: URLSessionTask>(
    in session: URLSession, _ create: @Sendable (URLSession) -> T
  ) throws -> T {
    try state.withLock { state in
      guard !state.isInvalidated else { throw URLError(.cancelled) }
      return create(session)
    }
  }

  /// `URLSession.data(for:)` with its task created through `makeTask`.
  func data(for request: URLRequest) async throws -> (Data, URLResponse) {
    let running = OSAllocatedUnfairLock<URLSessionDataTask?>(initialState: nil)
    return try await withTaskCancellationHandler {
      try await withCheckedThrowingContinuation { continuation in
        do {
          let task = try makeTask(in: urlSession) {
            $0.dataTask(with: request) { data, response, error in
              guard let data, let response, error == nil else {
                continuation.resume(throwing: error ?? URLError(.badServerResponse))
                return
              }
              continuation.resume(returning: (data, response))
            }
          }
          running.withLock { $0 = task }
          if Task.isCancelled { task.cancel() }
          task.resume()
        } catch {
          continuation.resume(throwing: error)
        }
      }
    } onCancel: {
      running.withLock { $0 }?.cancel()
    }
  }

  var sessionToken: String {
    state.withLock { $0.sessionToken }
  }

  /// Records a server-issued token. Returns false when unchanged or already ended.
  @discardableResult
  func updateSessionToken(_ token: String) -> Bool {
    state.withLock { state in
      guard !state.isInvalidated, state.sessionToken != token else { return false }
      state.sessionToken = token
      return true
    }
  }

  /// Tracks a derived `URLSession` so `invalidate()` cancels it too. A session
  /// registered after invalidation is cancelled immediately.
  func registerAuxiliarySession(_ session: URLSession) {
    let cancelNow = state.withLock { state -> Bool in
      guard !state.isInvalidated else { return true }
      state.auxiliarySessions[ObjectIdentifier(session)] = session
      return false
    }
    if cancelNow {
      session.invalidateAndCancel()
    }
  }

  func unregisterAuxiliarySession(_ session: URLSession) {
    state.withLock { _ = $0.auxiliarySessions.removeValue(forKey: ObjectIdentifier(session)) }
  }
}
