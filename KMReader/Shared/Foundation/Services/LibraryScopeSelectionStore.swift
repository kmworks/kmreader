//
// LibraryScopeSelectionStore.swift
//
//

import SwiftUI

/// The root library scope shared by browse surfaces, persisted per instance.
/// Pushed pages keep their own temporary scope so drilling down never rewrites
/// this selection.
@Observable
@MainActor
final class LibraryScopeSelectionStore {
  static let shared = LibraryScopeSelectionStore()

  var scope: LibraryBrowseScope = .all {
    didSet {
      guard scope != oldValue else { return }
      persistScope()
    }
  }

  @ObservationIgnored private var activeInstanceId: String = ""
  @ObservationIgnored private var loadGeneration = 0
  @ObservationIgnored private var loadedLibraries: [SidebarLibraryItem] = []
  @ObservationIgnored private var loadedLibrariesInstanceId: String = ""

  private init() {}

  func effectiveLibraryIds(pinned: [String]) -> [String] {
    scope.resolvedIds(pinned: pinned)
  }

  /// Restores the instance's persisted scope on first activation or instance
  /// switch; re-activating the same instance keeps the current selection.
  func loadSelection(for instanceId: String, pinnedIds: [String]) async {
    loadGeneration += 1
    let generation = loadGeneration

    guard !instanceId.isEmpty else {
      activeInstanceId = ""
      scope = .all
      return
    }

    guard activeInstanceId != instanceId else {
      scope = resolve(scope, pinnedIds: pinnedIds)
      return
    }

    // Detach before awaiting so writes during the switch never land on the
    // outgoing instance's row.
    activeInstanceId = ""
    let storedRaw = await fetchStoredScope(for: instanceId)
    guard isCurrentLoad(generation, instanceId: instanceId) else { return }

    let restored =
      storedRaw.flatMap(LibraryBrowseScope.init(rawValue:))
      ?? Self.defaultScope(pinnedIds: pinnedIds)
    activeInstanceId = instanceId
    scope = resolve(restored, pinnedIds: pinnedIds)
  }

  func unload() {
    loadGeneration += 1
    activeInstanceId = ""
    loadedLibrariesInstanceId = ""
    loadedLibraries = []
    scope = .all
  }

  func pinnedSelectionDidChange(from oldValue: [String], to newValue: [String]) {
    guard oldValue != newValue, newValue.isEmpty, scope == .pinned else { return }
    scope = .all
  }

  func librariesDidChange(_ libraries: [SidebarLibraryItem], pinnedIds: [String], instanceId: String) {
    guard AppConfig.current.instanceId == instanceId else { return }
    loadedLibrariesInstanceId = instanceId
    loadedLibraries = libraries
    guard activeInstanceId == instanceId else { return }
    scope = resolve(scope, pinnedIds: pinnedIds)
  }

  private static func defaultScope(pinnedIds: [String]) -> LibraryBrowseScope {
    pinnedIds.isEmpty ? .all : .pinned
  }

  private func resolve(_ scope: LibraryBrowseScope, pinnedIds: [String]) -> LibraryBrowseScope {
    switch scope {
    case .pinned:
      return pinnedIds.isEmpty ? .all : .pinned
    case .library(let id):
      guard loadedLibrariesInstanceId == activeInstanceId,
        !loadedLibraries.contains(where: { $0.libraryId == id })
      else { return scope }
      return Self.defaultScope(pinnedIds: pinnedIds)
    case .all:
      return scope
    }
  }

  private func isCurrentLoad(_ generation: Int, instanceId: String) -> Bool {
    generation == loadGeneration && AppConfig.current.instanceId == instanceId
  }

  private func persistScope() {
    let instanceId = activeInstanceId
    guard !instanceId.isEmpty, AppConfig.current.instanceId == instanceId else { return }
    let rawValue = scope.rawValue
    Task {
      do {
        let database = try await DatabaseOperator.database()
        try await database.updateBrowseScope(rawValue, instanceId: instanceId)
      } catch {
        AppLogger(.database).error(
          "Failed to persist library scope: \(error.localizedDescription)")
      }
    }
  }

  private func fetchStoredScope(for instanceId: String) async -> String? {
    do {
      let database = try await DatabaseOperator.database()
      return try await database.fetchBrowseScope(instanceId: instanceId)
    } catch {
      AppLogger(.database).error(
        "Failed to load library scope: \(error.localizedDescription)")
      return nil
    }
  }
}
