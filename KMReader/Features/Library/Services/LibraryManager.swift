//
// LibraryManager.swift
//
//

import Foundation
import SwiftUI

@MainActor
@Observable
class LibraryManager {
  static let shared = LibraryManager()

  private(set) var isLoading = false

  private var hasLoaded = false
  private var loadedInstanceId: String?

  func loadLibraries() async {
    let instanceId = AppConfig.current.instanceId
    guard !instanceId.isEmpty else {
      hasLoaded = false
      loadedInstanceId = nil
      return
    }

    if loadedInstanceId != instanceId {
      loadedInstanceId = instanceId
      hasLoaded = false
    }

    guard !hasLoaded else { return }

    isLoading = true
    defer { isLoading = false }

    // Local libraries live in GRDB; never fetch or replace them over the network.
    if AppConfig.current.isLocal {
      hasLoaded = true
      return
    }

    do {
      let fullLibraries = try await LibraryService.getLibraries()
      let infos = fullLibraries.map { LibraryInfo(id: $0.id, name: $0.name) }
      try await DatabaseOperator.database().replaceLibraries(infos, for: instanceId)
      hasLoaded = true
    } catch {
      ErrorManager.shared.alert(error: error)
    }
  }

  func getLibrary(id: String) async -> LibraryInfo? {
    let instanceId = AppConfig.current.instanceId
    guard !instanceId.isEmpty else {
      return nil
    }
    let libraries =
      (try? await DatabaseOperator.database().fetchLibraries(instanceId: instanceId)) ?? []
    return libraries.first { $0.id == id }
  }

  func refreshLibraries() async {
    hasLoaded = false
    await loadLibraries()
  }

  func removeLibraries(for instanceId: String) {
    Task {
      do {
        try await DatabaseOperator.database().deleteLibraries(instanceId: instanceId)
        if loadedInstanceId == instanceId {
          hasLoaded = false
          loadedInstanceId = nil
        }
      } catch {
        ErrorManager.shared.alert(error: error)
      }
    }
  }
}
