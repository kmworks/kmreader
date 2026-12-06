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
  var showServerImportPrompt = false
  private var isDatabaseReady = false
  private var isImporting = false
  private var isPromptClaimed = false
  private var accessedURLs = Set<URL>()

  private init() {}

  func handleIncomingFile(_ url: URL) {
    guard url.isFileURL,
      Self.supportedExtensions.contains(url.pathExtension.lowercased())
    else { return }

    guard !accessedURLs.contains(url) else { return }
    if url.startAccessingSecurityScopedResource() {
      accessedURLs.insert(url)
    }
    if !pendingURLs.contains(url) {
      pendingURLs.append(url)
    }
    processWhenReady()
  }

  func onDatabaseReady() {
    isDatabaseReady = true
    processWhenReady()
  }

  /// Releases held scopes if database startup failed on a cold launch.
  func cancelPendingAfterStartupFailure() {
    showServerImportPrompt = false
    pendingURLs = []
    releaseAccess(for: Array(accessedURLs))
  }

  /// Ensures only one main window presents the confirmation prompt at a time.
  func claimServerImportPrompt() -> Bool {
    guard !isPromptClaimed else { return false }
    isPromptClaimed = true
    return true
  }

  func confirmServerImport() {
    showServerImportPrompt = false
    isPromptClaimed = false
    Task {
      await importPending(confirmedOnServer: true)
    }
  }

  func cancelServerImport() {
    showServerImportPrompt = false
    isPromptClaimed = false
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
    for url in urls where accessedURLs.contains(url) {
      url.stopAccessingSecurityScopedResource()
      accessedURLs.remove(url)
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
