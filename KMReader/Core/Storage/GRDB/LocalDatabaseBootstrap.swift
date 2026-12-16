//
// LocalDatabaseBootstrap.swift
//

import Foundation
import GRDB

/// Single owner of opening, migrating, and wiring the local database for the process.
/// Scenes and non-UI entry points await the same preparation instead of opening their own.
@MainActor
@Observable
final class LocalDatabaseBootstrap {
  enum Phase {
    case idle
    case preparing
    case ready
    case failed(details: String)
  }

  static let shared = LocalDatabaseBootstrap()

  private(set) var phase: Phase = .idle

  @ObservationIgnored private var preparation: Task<Void, Error>?
  @ObservationIgnored private let logger = AppLogger(.database)

  private init() {}

  var isReady: Bool {
    if case .ready = phase { return true }
    return false
  }

  var failureDetails: String? {
    if case .failed(let details) = phase { return details }
    return nil
  }

  /// Waits until the database is ready, joining an in-flight preparation or retrying after a failure.
  func prepare() async throws {
    if isReady {
      return
    }
    if let preparation {
      try await preparation.value
      return
    }

    phase = .preparing
    let task = Task<Void, Error> {
      defer { preparation = nil }
      do {
        let queue = try await Task.detached(priority: .userInitiated) {
          try Self.makePreparedDatabaseQueue()
        }.value
        CustomFontStore.shared.configure(with: queue)
        await DatabaseOperator.configure(databaseQueue: queue)
        _ = OfflineManager.shared
        phase = .ready
        Self.scheduleLaunchMaintenance()
      } catch {
        let details = String(describing: error)
        logger.error("Failed to prepare local database: \(details)")
        phase = .failed(details: details)
        throw error
      }
    }
    preparation = task
    try await task.value
  }

  /// Wipes all local data so the next `prepare()` starts from a fresh database.
  /// Only a failed startup can reset: an open database is never deleted underneath its connection.
  func resetLocalData() throws {
    guard case .failed = phase else { return }

    do {
      try LocalDataResetService.resetAllLocalData()
    } catch {
      let details = String(describing: error)
      logger.error("Failed to reset local data: \(details)")
      phase = .failed(details: details)
      throw error
    }
    phase = .idle
  }

  private nonisolated static func makePreparedDatabaseQueue() throws -> DatabaseQueue {
    let queue = try LocalDatabase.open()
    try LocalDatabase.migrate(queue)
    return queue
  }

  private static func scheduleLaunchMaintenance() {
    Task.detached(priority: .utility) {
      do {
        _ = try await OfflineManager.shared.cleanupOrphanedFiles()
      } catch {
        AppLogger(.offline).error("Failed to clean orphaned offline files at launch: \(error)")
      }
    }
  }
}
