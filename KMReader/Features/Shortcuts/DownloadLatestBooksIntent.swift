//
// DownloadLatestBooksIntent.swift
//

#if os(iOS) || os(macOS)
  import AppIntents
  import Foundation

  /// Queues the newest books on the current server for offline reading,
  /// mirroring the Recently Added Books "Download Latest" action.
  struct DownloadLatestBooksIntent: AppIntent {
    static let title: LocalizedStringResource = "Download Latest Books"
    static let description = IntentDescription(
      "Queues the most recently added books on the current Komga server for offline reading."
    )

    @Parameter(
      title: "Number of Books",
      default: 20,
      inclusiveRange: (1, 100)
    )
    var count: Int

    static var parameterSummary: some ParameterSummary {
      Summary("Download latest \(\.$count) books")
    }

    @MainActor
    func perform() async throws -> some IntentResult & ReturnsValue<Int> & ProvidesDialog {
      try await LocalDatabaseBootstrap.shared.prepare()

      let current = AppConfig.current
      guard AppConfig.isLoggedIn, !current.instanceId.isEmpty else {
        throw ShortcutIntentError.notSignedIn
      }
      let instanceId = current.instanceId
      guard !current.isLocal else { throw ShortcutIntentError.localLibrary }
      guard !current.protected, await !Self.isServerProtected(instanceId: instanceId) else {
        throw ShortcutIntentError.protectedServer
      }
      guard !AppConfig.isOffline else { throw ShortcutIntentError.offline }
      guard current.capabilities.canReadOnline else { throw ShortcutIntentError.notPermitted }

      await DashboardLibrarySelectionStore.loadSelection(for: instanceId, preferCachedIfUnset: true)
      let libraryIds = LibraryScopeSelectionStore.shared.effectiveLibraryIds(
        pinned: AppConfig.dashboard.libraryIds
      )

      let result = try await DashboardOfflineQueueService.queueLatestBooks(
        section: .recentlyAddedBooks,
        libraryIds: libraryIds,
        instanceId: instanceId,
        count: count
      )

      if result.queuedCount > 0 {
        OfflineManager.shared.triggerSync(instanceId: instanceId, restart: true)
        return .result(
          value: result.queuedCount,
          dialog: "Queued \(result.queuedCount) books for offline reading."
        )
      }
      if result.foundBooks {
        return .result(value: 0, dialog: "No new books were added to the offline queue.")
      }
      return .result(value: 0, dialog: "No books found to queue for offline reading.")
    }

    /// Fails closed: an unreadable protection state counts as protected.
    private static func isServerProtected(instanceId: String) async -> Bool {
      do {
        return try await DatabaseOperator.database().isServerProtected(instanceId: instanceId)
      } catch {
        AppLogger(.app).error("Failed to check protected server state for Shortcuts: \(error)")
        return true
      }
    }
  }
#endif
