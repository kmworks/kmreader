//
// LocalInstanceService.swift
//
//

import Foundation
import GRDB

/// Owns the built-in, server-less local instance and its default managed library.
nonisolated enum LocalInstanceService {
  private static let logger = AppLogger(.auth)

  /// Idempotently creates the local instance, default library, and managed source.
  @discardableResult
  static func ensureLocalInstance() async throws -> ServerDisplayItem {
    let database = try await DatabaseOperator.database()
    let displayName = String(localized: "On My Device")

    try await database.write { db in
      let existingInstance = try KomgaInstance.fetchOne(db, key: LocalInstance.id)
      var instance =
        existingInstance
        ?? KomgaInstance(
          id: LocalInstance.id,
          name: displayName,
          serverURL: "",
          username: "local",
          authToken: "",
          isAdmin: false
        )
      instance.name = displayName
      instance.serverURL = ""
      instance.authToken = ""
      instance.isAdmin = false
      if existingInstance == nil {
        instance.lastUsedAt = Date()
      }
      try instance.save(db)

      let existingLibrary =
        try KomgaLibrary
        .filter(
          Column("instance_id") == LocalInstance.instanceId
            && Column("library_id") == LocalInstance.defaultLibraryId
        )
        .fetchOne(db)
      if existingLibrary == nil {
        var library = KomgaLibrary(
          instanceId: LocalInstance.instanceId,
          libraryId: LocalInstance.defaultLibraryId,
          name: displayName,
          fileSize: 0,
          booksCount: 0,
          seriesCount: 0,
          sidecarsCount: 0
        )
        try library.save(db)
      }

      if try LocalSource.fetchOne(
        db,
        key: ["instance_id": LocalInstance.instanceId, "library_id": LocalInstance.defaultLibraryId]
      ) == nil {
        var source = LocalSource(
          instanceId: LocalInstance.instanceId,
          libraryId: LocalInstance.defaultLibraryId,
          kind: .managed,
          displayPath: BookStorageLayout.localLibraryDirectoryURL().path
        )
        try source.save(db)
      }
    }

    guard let item = try await database.fetchServerDisplayItem(instanceId: LocalInstance.instanceId) else {
      throw AppErrorType.unknown(message: "Failed to load local library instance.")
    }
    logger.info("✅ Local instance ready")
    return item
  }

  /// Ensures the local instance exists, switches the active session to it,
  /// and reconciles managed files in the background.
  @MainActor
  static func enterLocalLibrary(
    authViewModel: AuthViewModel,
    policy: InstanceSwitchPolicy = .interactive
  ) async -> Bool {
    do {
      let item = try await ensureLocalInstance()
      let switched = await authViewModel.switchTo(instance: item, policy: policy)
      if switched {
        Task {
          await LocalLibraryReconciler.shared.reconcileIfNeeded(force: true)
        }
      }
      return switched
    } catch {
      if !policy.isQuiet {
        ErrorManager.shared.alert(error: error)
      }
      return false
    }
  }
}
