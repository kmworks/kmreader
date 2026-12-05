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
  private var accessedURLs: [URL] = []

  private init() {}

  func handleIncomingFile(_ url: URL) {
    guard url.isFileURL,
      Self.supportedExtensions.contains(url.pathExtension.lowercased())
    else { return }

    if url.startAccessingSecurityScopedResource() {
      accessedURLs.append(url)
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

  func confirmServerImport() {
    showServerImportPrompt = false
    Task {
      await importPending()
    }
  }

  func cancelServerImport() {
    showServerImportPrompt = false
    pendingURLs = []
    releaseAccessedURLs()
  }

  private func processWhenReady() {
    guard isDatabaseReady, !isImporting, !pendingURLs.isEmpty else { return }
    if AppConfig.current.isLocal {
      Task {
        await importPending()
      }
    } else {
      showServerImportPrompt = true
    }
  }

  private func importPending() async {
    guard !isImporting else { return }
    let urls = pendingURLs
    pendingURLs = []
    guard !urls.isEmpty else {
      releaseAccessedURLs()
      return
    }

    isImporting = true
    defer {
      isImporting = false
      releaseAccessedURLs()
    }
    _ = await LocalLibraryImporter.shared.importFiles(from: urls)
  }

  private func releaseAccessedURLs() {
    for url in accessedURLs {
      url.stopAccessingSecurityScopedResource()
    }
    accessedURLs = []
  }
}
