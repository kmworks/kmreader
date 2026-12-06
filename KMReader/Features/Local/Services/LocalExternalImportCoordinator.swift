//
// LocalExternalImportCoordinator.swift
//
//

import Foundation

/// Receives book files opened via Files "Open With", Share Sheet, or Finder
/// "Open With", importing them into the server-less local library.
@MainActor
@Observable
final class LocalExternalImportCoordinator {
  static let shared = LocalExternalImportCoordinator()

  private static let supportedExtensions: Set<String> = ["cbz", "cbr", "zip", "rar", "epub", "pdf"]

  private(set) var pendingURLs: [URL] = []
  private(set) var showServerImportPrompt = false
  private(set) var promptOwnerId: UUID?
  private var isDatabaseReady = false
  private var isImporting = false
  private var livePromptWindows = Set<UUID>()
  private var accessedURLs: [URL: (count: Int, didStart: Bool)] = [:]

  private init() {}

  func handleIncomingFile(_ url: URL) {
    guard url.isFileURL,
      Self.supportedExtensions.contains(url.pathExtension.lowercased())
    else { return }

    // Duplicate deliveries of an already-pending URL are ignored.
    guard !pendingURLs.contains(url) else { return }
    if var entry = accessedURLs[url] {
      entry.count += 1
      accessedURLs[url] = entry
    } else {
      accessedURLs[url] = (1, url.startAccessingSecurityScopedResource())
    }
    pendingURLs.append(url)
    processWhenReady()
  }

  func onDatabaseReady() {
    isDatabaseReady = true
    processWhenReady()
  }

  /// Releases held scopes if database startup failed on a cold launch.
  func cancelPendingAfterStartupFailure() {
    promptOwnerId = nil
    showServerImportPrompt = false
    pendingURLs = []
    for (url, entry) in accessedURLs where entry.didStart {
      url.stopAccessingSecurityScopedResource()
    }
    accessedURLs.removeAll()
  }

  func registerPromptWindow(_ id: UUID) {
    livePromptWindows.insert(id)
    reclaimStalePromptIfNeeded()
  }

  func unregisterPromptWindow(_ id: UUID) {
    livePromptWindows.remove(id)
    releaseServerImportPrompt(owner: id)
  }

  /// Recovers if the system discarded a scene without delivering `onDisappear`.
  func reclaimStalePromptIfNeeded() {
    if let owner = promptOwnerId, !livePromptWindows.contains(owner) {
      promptOwnerId = nil
    }
  }

  /// Grants the confirmation prompt to one window at a time.
  func claimServerImportPrompt(owner: UUID) -> Bool {
    guard showServerImportPrompt, livePromptWindows.contains(owner) else { return false }
    if let current = promptOwnerId {
      return current == owner
    }
    promptOwnerId = owner
    return true
  }

  /// Releases an unanswered claim when its window closes so another visible
  /// window can present the prompt instead of dropping the pending files.
  func releaseServerImportPrompt(owner: UUID) {
    guard promptOwnerId == owner else { return }
    promptOwnerId = nil
  }

  func confirmServerImport(owner: UUID) {
    guard promptOwnerId == owner else { return }
    promptOwnerId = nil
    showServerImportPrompt = false
    Task {
      await importPending(confirmedOnServer: true)
    }
  }

  func cancelServerImport(owner: UUID) {
    guard promptOwnerId == owner else { return }
    promptOwnerId = nil
    showServerImportPrompt = false
    let cancelled = pendingURLs
    pendingURLs = []
    releaseAccess(for: cancelled)
  }

  private func processWhenReady() {
    guard isDatabaseReady, !isImporting, !pendingURLs.isEmpty, !showServerImportPrompt else { return }
    if AppConfig.current.isLocal {
      Task {
        await importPending()
      }
    } else {
      showServerImportPrompt = true
    }
  }

  private func importPending(confirmedOnServer: Bool = false) async {
    guard !isImporting else { return }
    isImporting = true
    defer {
      isImporting = false
      // Files that arrived mid-import are picked up immediately.
      processWhenReady()
    }

    while !pendingURLs.isEmpty {
      if !AppConfig.current.isLocal, !confirmedOnServer {
        // Wait for user confirmation on Komga instances. Files arriving
        // during a confirmed batch join that confirmed import.
        return
      }
      let batch = pendingURLs
      pendingURLs.removeAll()
      let outcomes = await LocalLibraryImporter.shared.importFilesWithResults(from: batch)
      let removableCopies = outcomes.compactMap { outcome -> URL? in
        switch outcome.result {
        case .imported, .duplicate:
          return outcome.url
        case .failed:
          return nil
        }
      }
      cleanupTemporaryInboxCopies(for: removableCopies)
      releaseAccess(for: batch)
    }
  }

  private func releaseAccess(for urls: [URL]) {
    for url in urls {
      guard var entry = accessedURLs[url] else { continue }
      if entry.count <= 1 {
        if entry.didStart {
          url.stopAccessingSecurityScopedResource()
        }
        accessedURLs.removeValue(forKey: url)
      } else {
        entry.count -= 1
        accessedURLs[url] = entry
      }
    }
  }

  /// iOS may hand Open-In files as copies inside `Documents/Inbox` or `tmp/`.
  /// Remove copies that were imported or already in the library so they don't
  /// duplicate storage or linger in Files; keep failed copies untouched.
  private func cleanupTemporaryInboxCopies(for urls: [URL]) {
    let documentsPath = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)
      .first?.resolvingSymlinksInPath().path
    let tempPath = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().path
    let managedPath = BookStorageLayout.localLibraryDirectoryURL()
      .resolvingSymlinksInPath().path

    for url in urls {
      let path = url.resolvingSymlinksInPath().path
      guard !path.hasPrefix(managedPath + "/") else { continue }
      let isInbox = documentsPath.map { path.hasPrefix($0 + "/Inbox/") } ?? false
      let isTemp = path.hasPrefix(tempPath + "/")
      if isInbox || isTemp {
        try? FileManager.default.removeItem(at: url)
      }
    }
  }
}
