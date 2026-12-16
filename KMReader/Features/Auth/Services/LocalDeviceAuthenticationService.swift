//
// LocalDeviceAuthenticationService.swift
//

import Foundation

#if os(iOS) || os(macOS)
  import LocalAuthentication
#endif

@MainActor
final class LocalDeviceAuthenticationService {
  static let shared = LocalDeviceAuthenticationService()

  private let protectedAccessCacheDuration: TimeInterval = 5 * 60
  private var protectedAccessExpiresAt: Date?

  #if os(iOS) || os(macOS)
    private var protectedContext: LAContext?
  #endif

  private init() {}

  var canAuthenticate: Bool {
    #if os(iOS) || os(macOS)
      let context = LAContext()
      var error: NSError?
      return context.canEvaluatePolicy(.deviceOwnerAuthentication, error: &error)
    #else
      return false
    #endif
  }

  var hasProtectedAccess: Bool {
    guard let expiresAt = protectedAccessExpiresAt else { return false }
    return expiresAt > Date()
  }

  func authenticateProtectedAccess(
    reason: String,
    onFailure: @MainActor (String) -> Void = { ErrorManager.shared.notify(message: $0) }
  ) async -> Bool {
    guard !Task.isCancelled else { return false }
    if hasProtectedAccess { return true }

    #if os(iOS) || os(macOS)
      let context = LAContext()
      protectedContext?.invalidate()
      protectedContext = context
      defer {
        if protectedContext === context { protectedContext = nil }
      }
      do {
        let authenticated = try await context.evaluatePolicy(.deviceOwnerAuthentication, localizedReason: reason)
        // A queued success from before backgrounding cannot renew revoked access.
        guard authenticated, protectedContext === context, !Task.isCancelled else { return false }
        protectedAccessExpiresAt = Date().addingTimeInterval(protectedAccessCacheDuration)
        return true
      } catch {
        guard protectedContext === context, !Task.isCancelled, !isCancellation(error) else { return false }
        if isUnavailable(error) {
          onFailure(String(localized: "Device authentication is not available on this device."))
        } else {
          onFailure(String(localized: "Authentication failed."))
        }
        return false
      }
    #else
      onFailure(String(localized: "Device authentication is not available on this device."))
      return false
    #endif
  }

  func clearProtectedAccess() {
    protectedAccessExpiresAt = nil
    #if os(iOS) || os(macOS)
      protectedContext?.invalidate()
      protectedContext = nil
    #endif
  }

  #if os(iOS) || os(macOS)
    private func isCancellation(_ error: Error) -> Bool {
      guard let laError = error as? LAError else { return false }
      switch laError.code {
      case .appCancel, .systemCancel, .userCancel:
        return true
      default:
        return false
      }
    }

    private func isUnavailable(_ error: Error) -> Bool {
      guard let laError = error as? LAError else { return false }
      switch laError.code {
      case .biometryLockout, .biometryNotAvailable, .biometryNotEnrolled, .passcodeNotSet:
        return true
      default:
        return false
      }
    }
  #endif
}
