//
// ProtectedServerFallbackService.swift
//

#if os(iOS)
  import Foundation

  /// Moves the session off a protected server instead of asking to unlock it again.
  @MainActor
  enum ProtectedServerFallbackService {
    static func isFallbackRequired(instanceId: String) async -> Bool {
      guard AppConfig.protectedServerAutoSwitch,
        !LocalDeviceAuthenticationService.shared.hasProtectedAccess,
        let database = await DatabaseOperator.databaseIfConfigured()
      else { return false }
      return (try? await database.isServerProtected(instanceId: instanceId)) ?? false
    }

    static func switchAway(authViewModel: AuthViewModel) async {
      // Unstructured: the switch changes the instance id, which cancels the
      // view task that called us.
      let switched = await Task { await switchToFallback(authViewModel: authViewModel) }.value
      if !switched {
        authViewModel.logout(clearCurrent: true)
      }
    }

    private static func switchToFallback(authViewModel: AuthViewModel) async -> Bool {
      let fallbackId = AppConfig.protectedServerFallbackInstanceId
      if !fallbackId.isEmpty,
        let database = await DatabaseOperator.databaseIfConfigured(),
        let instance = try? await database.fetchServerDisplayItem(instanceId: fallbackId),
        !instance.protected
      {
        return await authViewModel.switchTo(instance: instance)
      }
      return await LocalInstanceService.enterLocalLibrary(authViewModel: authViewModel)
    }
  }
#endif
