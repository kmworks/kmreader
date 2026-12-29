//
// OfflineManager+Transfers.swift
//

import Combine
import Foundation
import OSLog
import UniformTypeIdentifiers

#if os(iOS)
  import UIKit
#endif

/// In-process book transfers (archives, PDF, EPUB, pages) and completion.
extension OfflineManager {
  func startForegroundDownload(
    instanceId: String, info: DownloadInfo, session: InstanceSession, token: UUID, bookDir: URL
  ) async -> DownloadStartOutcome {
    #if os(iOS)
      foregroundDownloadInfoByBookId[info.bookId] = (instanceId: instanceId, info: info)
      await startDownloadLiveActivity(
        instanceId: instanceId, seriesTitle: info.seriesTitle, bookInfo: info.bookInfo)
    #endif

    // Preparation may have been cancelled or its session ended while progress was shown.
    guard !Task.isCancelled, preparationTokens[info.bookId] == token,
      (try? session.requireLatestActive()) != nil
    else {
      releaseCancelledPreparation(instanceId: instanceId, bookId: info.bookId, token: token)
      return .stop
    }

    let transferToken = UUID()
    activeTaskTokens[info.bookId] = transferToken
    activeTasks[info.bookId] = Task { [weak self, logger] in
      guard let self else { return }
      do {
        logger.info("⬇️ Starting download for book: \(info.bookInfo) (\(info.bookId))")

        switch info.kind {
        case .epubWebPub, .epubDivina:
          try await downloadEpub(
            instanceId: instanceId, bookId: info.bookId, kind: info.kind, session: session, to: bookDir)
        case .pdf:
          try await downloadPdfFile(bookId: info.bookId, session: session, to: bookDir)
        case .archiveImages(let format):
          try await downloadImageArchive(
            instanceId: instanceId, bookId: info.bookId, format: format, session: session, to: bookDir)
        case .pages:
          try await downloadPages(instanceId: instanceId, bookId: info.bookId, session: session, to: bookDir)
        }

        #if os(iOS)
          await self.updateDownloadLiveActivityProcessing(
            bookId: info.bookId,
            instanceId: instanceId,
            seriesTitle: info.seriesTitle,
            kind: info.kind
          )
        #endif

        // Mark complete in local database
        let didFinalize = await finalizeDownload(
          instanceId: instanceId,
          bookId: info.bookId,
          bookDir: bookDir,
          owner: .transfer(transferToken)
        )
        #if os(iOS)
          await self.finishForegroundLiveActivity(bookId: info.bookId, instanceId: instanceId)
        #endif
        guard didFinalize else { return }
        logger.info("✅ Download complete for book: \(info.bookId)")

        // Trigger next download
        await syncDownloadQueue(instanceId: instanceId)

      } catch {
        await self.handleForegroundTransferFailure(
          instanceId: instanceId,
          bookId: info.bookId,
          transferToken: transferToken,
          bookDir: bookDir,
          error: error
        )
      }
    }
    return .started
  }

  /// Runs on `OfflineManager` so each ownership check and the destructive step it
  /// guards execute in one uninterrupted actor turn.
  private func handleForegroundTransferFailure(
    instanceId: String,
    bookId: String,
    transferToken: UUID,
    bookDir: URL,
    error: Error
  ) async {
    let outcome = await failureOutcome(after: error, instanceId: instanceId, bookId: bookId)
    // A cancelled or replaced attempt leaves its files and task to whoever revoked it.
    guard ownsActiveTask(bookId: bookId, token: transferToken) else { return }
    if Task.isCancelled {
      try? FileManager.default.removeItem(at: bookDir)
      logger.info("⛔ Download cancelled for book: \(bookId)")
    } else if outcome == .keepPending {
      // Finished pages stay on disk so the retry resumes where this attempt stopped.
      #if os(iOS)
        await finishForegroundLiveActivity(bookId: bookId, instanceId: instanceId)
      #endif
      await keepPending(bookId: bookId, instanceId: instanceId, after: error)
      return
    } else if outcome == .remove {
      logger.info("🧹 Book \(bookId) no longer exists on server; removing local record")
      let removed = await removeBookAfterPermanentNotFound(bookId: bookId, instanceId: instanceId)
      #if os(iOS)
        await finishForegroundLiveActivity(bookId: bookId, instanceId: instanceId)
      #endif
      if removed {
        await syncDownloadQueue(instanceId: instanceId)
      }
      return
    } else {
      logger.error("❌ Download failed for book \(bookId): \(error)")
      guard
        await persistDownloadStatus(
          bookId: bookId,
          instanceId: instanceId,
          status: .failed(error: error.diagnosticDescription)
        )
      else {
        // The terminal write did not land: keep the files and stop without advancing
        // the queue, but retire the attempt so waiting readers and later retries are
        // not blocked behind a finished task.
        resumeReadingWaiters(
          instanceId: instanceId, bookId: bookId,
          status: .failed(error: error.diagnosticDescription))
        if ownsActiveTask(bookId: bookId, token: transferToken) {
          removeActiveTask(bookId)
        }
        #if os(iOS)
          await finishForegroundLiveActivity(bookId: bookId, instanceId: instanceId)
        #endif
        return
      }
      guard ownsActiveTask(bookId: bookId, token: transferToken) else { return }
      try? FileManager.default.removeItem(at: bookDir)
      await postDownloadProjectionDidChange(bookId: bookId, instanceId: instanceId)
      await refreshQueueStatus(instanceId: instanceId)
    }
    guard ownsActiveTask(bookId: bookId, token: transferToken) else { return }
    removeActiveTask(bookId)
    #if os(iOS)
      await finishForegroundLiveActivity(bookId: bookId, instanceId: instanceId)
    #endif

    // Trigger next download even on failure or cancellation
    await syncDownloadQueue(instanceId: instanceId)
  }

  @discardableResult
  func savePageMetadataFromServer(
    instanceId: String, bookId: String, session: InstanceSession, bookDir: URL? = nil
  ) async throws -> [BookPage] {
    let pages = try await BookService.getBookPages(id: bookId, session: session)
    try? await DatabaseOperator.database().updateBookPages(
      bookId: bookId, instanceId: instanceId, pages: pages)
    if let bookDir {
      try BookStorageLayout.writeArchivePagesSidecar(pages, to: bookDir)
    }

    return pages
  }

  func saveDivinaManifestTOCFromServerIfAvailable(
    instanceId: String, bookId: String, session: InstanceSession
  ) async {
    if let manifest = try? await BookService.getBookManifest(id: bookId, session: session) {
      await saveDivinaManifestTOC(instanceId: instanceId, bookId: bookId, manifest: manifest)
    }
  }

  func saveDivinaManifestTOC(
    instanceId: String,
    bookId: String,
    manifest: DivinaManifest
  ) async {
    let toc = await ReaderManifestService(bookId: bookId).parseTOC(manifest: manifest)
    try? await DatabaseOperator.database().updateBookTOC(bookId: bookId, instanceId: instanceId, toc: toc)
  }

  func downloadImageArchive(
    instanceId: String,
    bookId: String,
    format: DownloadedImageArchiveFormat,
    session: InstanceSession,
    to bookDir: URL
  ) async throws {
    let pages = try await savePageMetadataFromServer(
      instanceId: instanceId, bookId: bookId, session: session, bookDir: bookDir)

    await DownloadProgressTracker.shared.updateProgress(bookId: bookId, value: 0.0)

    let archiveFile = bookDir.appendingPathComponent(format.fileName)
    _ = try await BookService.downloadBookFile(bookId: bookId, to: archiveFile, session: session)
    BookStorageLayout.excludeFromBackupIfNeeded(at: archiveFile)

    await DownloadProgressTracker.shared.updateProgress(bookId: bookId, value: 1.0)
    #if os(iOS)
      await updateDownloadLiveActivityProgress(
        bookId: bookId,
        progress: 1.0,
        bookInfoOverride: String(localized: "Validating offline archive...")
      )
    #endif

    try Task.checkCancellation()
    try await BookContentStore.shared.validateImageArchiveFile(archiveFile: archiveFile, pages: pages)

    await DownloadProgressTracker.shared.updateProgress(bookId: bookId, value: 1.0)
    #if os(iOS)
      await updateDownloadLiveActivityProgress(bookId: bookId, progress: 1.0)
    #endif
  }

  func downloadEpub(
    instanceId: String,
    bookId: String,
    kind: DownloadContentKind,
    session: InstanceSession,
    to bookDir: URL
  ) async throws {
    switch kind {
    case .epubWebPub:
      try await savePageMetadataFromServer(
        instanceId: instanceId, bookId: bookId, session: session, bookDir: bookDir)
      let webPubManifest = try await BookService.getBookWebPubManifest(bookId: bookId, session: session)
      try? await DatabaseOperator.database().updateBookWebPubManifest(
        bookId: bookId,
        instanceId: instanceId,
        manifest: webPubManifest
      )
      try BookStorageLayout.writeWebPubManifestSidecar(webPubManifest, to: bookDir)
    case .epubDivina:
      let manifest = try await BookService.getBookManifest(id: bookId, session: session)
      await saveDivinaManifestTOC(instanceId: instanceId, bookId: bookId, manifest: manifest)
      _ = try await savePageMetadataFromServer(
        instanceId: instanceId, bookId: bookId, session: session, bookDir: bookDir)
    default:
      return
    }

    await DownloadProgressTracker.shared.updateProgress(bookId: bookId, value: 0.0)

    let epubFile = bookDir.appendingPathComponent(BookStorageLayout.epubFileName)
    _ = try await BookService.downloadBookFile(bookId: bookId, to: epubFile, session: session)
    BookStorageLayout.excludeFromBackupIfNeeded(at: epubFile)
    try await BookContentStore.shared.validateEpubArchiveFile(epubFile, bookId: bookId)

    await DownloadProgressTracker.shared.updateProgress(bookId: bookId, value: 1.0)
    #if os(iOS)
      await updateDownloadLiveActivityProgress(bookId: bookId, progress: 1.0)
    #endif
  }

  func finalizeExistingImageArchiveFile(
    info: DownloadInfo,
    bookDir: URL
  ) async throws {
    guard case .archiveImages(let format) = info.kind else { return }
    let archiveFile = bookDir.appendingPathComponent(format.fileName)
    var pages = (try? BookStorageLayout.readArchivePagesSidecar(from: bookDir)) ?? []
    if pages.isEmpty {
      pages = (try? await DatabaseOperator.database().fetchPages(id: info.bookId)) ?? []
    }
    guard !pages.isEmpty else {
      throw AppErrorType.missingRequiredData(
        message: "Missing page metadata for offline image archive validation."
      )
    }
    try await BookContentStore.shared.validateImageArchiveFile(archiveFile: archiveFile, pages: pages)
  }

  func downloadPdfFile(bookId: String, session: InstanceSession, to bookDir: URL) async throws {
    let fileURL = bookDir.appendingPathComponent(BookStorageLayout.pdfFileName)
    _ = try await BookService.downloadBookFile(bookId: bookId, to: fileURL, session: session)
    BookStorageLayout.excludeFromBackupIfNeeded(at: fileURL)
    await DownloadProgressTracker.shared.updateProgress(bookId: bookId, value: 1.0)
    #if os(iOS)
      await updateDownloadLiveActivityProgress(bookId: bookId, progress: 1.0)
    #endif
  }

  func hasCompletedOfflineResources(kind: DownloadContentKind, bookDir: URL) -> Bool {
    switch kind {
    case .archiveImages:
      return BookStorageLayout.existingImageArchiveFileURL(in: bookDir) != nil
        || BookStorageLayout.directoryContainsPageImages(bookDir)
    case .epubWebPub:
      return BookStorageLayout.existingEpubFileURL(in: bookDir) != nil
        || (try? BookStorageLayout.directoryContainsFiles(BookStorageLayout.webPubRootDirectoryURL(bookDir: bookDir)))
          == true
    case .epubDivina:
      return BookStorageLayout.existingEpubFileURL(in: bookDir) != nil
        || BookStorageLayout.directoryContainsPageImages(bookDir)
    default:
      return true
    }
  }

  func imageArchiveFileURL(for kind: DownloadContentKind, bookDir: URL) -> URL? {
    guard case .archiveImages(let format) = kind else { return nil }
    return bookDir.appendingPathComponent(format.fileName)
  }

  func downloadPages(
    instanceId: String, bookId: String, session: InstanceSession, to bookDir: URL
  ) async throws {
    let pages = try await savePageMetadataFromServer(
      instanceId: instanceId, bookId: bookId, session: session, bookDir: bookDir)
    await saveDivinaManifestTOCFromServerIfAvailable(instanceId: instanceId, bookId: bookId, session: session)

    var pagesToDownload: [BookPage] = []

    for page in pages {
      let ext = page.detectedUTType?.preferredFilenameExtension ?? "jpg"
      let destination = bookDir.appendingPathComponent("page-\(page.number).\(ext)")

      if FileManager.default.fileExists(atPath: destination.path) {
        continue
      }

      if await copyCachedPageIfAvailable(
        instanceId: instanceId,
        bookId: bookId,
        page: page,
        destination: destination
      ) {
        continue
      }

      pagesToDownload.append(page)
    }

    let total = Double(pages.count)
    var completedCount = pages.count - pagesToDownload.count
    if total > 0, completedCount > 0 {
      let progress = Double(completedCount) / total
      await DownloadProgressTracker.shared.updateProgress(bookId: bookId, value: progress)
    }

    if pagesToDownload.isEmpty {
      await DownloadProgressTracker.shared.updateProgress(bookId: bookId, value: 1.0)
      return
    }

    try await withThrowingTaskGroup(of: Void.self) { group in
      let maxConcurrent = 4
      var active = 0
      var iterator = pagesToDownload.makeIterator()

      func submitNext() {
        if let page = iterator.next() {
          let ext = page.detectedUTType?.preferredFilenameExtension ?? "jpg"
          group.addTask {
            try Task.checkCancellation()
            let fileName = "page-\(page.number).\(ext)"
            let dest = bookDir.appendingPathComponent(fileName)

            if !FileManager.default.fileExists(atPath: dest.path) {
              let (data, _) = try await BookService.getBookPage(
                bookId: bookId, page: page.number, session: session)
              try data.write(to: dest, options: [.atomic])
              BookStorageLayout.excludeFromBackupIfNeeded(at: dest)
            }
          }
          active += 1
        }
      }

      // Initial fill
      for _ in 0..<maxConcurrent {
        submitNext()
      }

      while active > 0 {
        try await group.next()
        active -= 1
        completedCount += 1

        let progress = Double(completedCount) / total

        // Update in-memory progress for UI
        await DownloadProgressTracker.shared.updateProgress(bookId: bookId, value: progress)

        submitNext()
      }
    }
  }

  func copyCachedPageIfAvailable(
    instanceId: String,
    bookId: String,
    page: BookPage,
    destination: URL
  ) async -> Bool {
    if FileManager.default.fileExists(atPath: destination.path) {
      return true
    }

    guard
      let cachedURL = await BookContentStore.shared.cachedPageImageURL(
        instanceId: instanceId, bookId: bookId, page: page)
    else {
      return false
    }

    do {
      try FileManager.default.copyItem(at: cachedURL, to: destination)
      BookStorageLayout.excludeFromBackupIfNeeded(at: destination)
      return true
    } catch {
      logger.error("❌ Failed to copy cached page for book \(bookId) page \(page.number): \(error)")
      return false
    }
  }

  func clearCachesAfterDownload(bookId: String, instanceId: String) async {
    await ImageCache.clearDiskCache(forBookId: bookId, instanceId: instanceId)
  }

  /// Who owns a completion, checked after persistence before clearing the book's task.
  enum CompletionOwner {
    /// A live transfer registered in `activeTasks` / `activeTaskTokens`.
    case transfer(UUID)
    /// A synchronous cached completion still owned by its preparation.
    case preparation(UUID)
    case none
  }

  private func stillOwnsCompletion(bookId: String, owner: CompletionOwner) -> Bool {
    switch owner {
    case .transfer(let token): return ownsActiveTask(bookId: bookId, token: token)
    case .preparation(let token): return preparationTokens[bookId] == token
    case .none: return true
    }
  }

  func finalizeDownload(
    instanceId: String,
    bookId: String,
    bookDir: URL,
    owner: CompletionOwner = .none
  ) async -> Bool {
    // A transfer cancelled during its final progress update must not overwrite the
    // status its cancellation owner wrote.
    guard stillOwnsCompletion(bookId: bookId, owner: owner) else { return false }
    let completedAt = Date()
    let didPersist = await persistDownloadStatus(
      bookId: bookId,
      instanceId: instanceId,
      status: .downloaded,
      downloadAt: completedAt
    )
    await postDownloadProjectionDidChange(bookId: bookId, instanceId: instanceId)
    await refreshQueueStatus(instanceId: instanceId)
    await clearCachesAfterDownload(bookId: bookId, instanceId: instanceId)
    // The completion may have been cancelled or replaced while persisting; never
    // clear a replacement's task.
    let stillOwned = stillOwnsCompletion(bookId: bookId, owner: owner)
    if stillOwned {
      #if os(iOS)
        if case .transfer = owner {
          clearBackgroundDownloadContext(bookId: bookId)
        }
      #endif
      removeActiveTask(bookId)
    }
    guard didPersist else {
      if stillOwned {
        resumeReadingWaiters(
          instanceId: instanceId,
          bookId: bookId,
          status: .failed(
            error: String(localized: "Failed to save download status. Please try again."))
        )
      }
      return false
    }
    // Scheduled as soon as the completion is durable; the update itself is guarded
    // transactionally against later cancellations.
    scheduleDownloadedSizeUpdate(
      instanceId: instanceId, bookId: bookId, bookDir: bookDir, completedAt: completedAt)
    guard stillOwned else { return false }

    #if os(iOS) || os(macOS)
      let compositeId = CompositeID.generate(instanceId: instanceId, id: bookId)
      if let book = try? await DatabaseOperator.database().fetchBook(id: compositeId) {
        SpotlightIndexService.indexBook(book, instanceId: instanceId)
      }
    #endif
    return true
  }

  /// Records the directory size only while the book still reflects the completion that
  /// scheduled it, so a cancellation or re-download meanwhile is never overwritten.
  func scheduleDownloadedSizeUpdate(
    instanceId: String,
    bookId: String,
    bookDir: URL,
    completedAt: Date
  ) {
    Task.detached {
      guard let size = try? BookStorageLayout.calculateDirectorySize(bookDir) else { return }
      do {
        try await DatabaseOperator.database().recordDownloadedSizeIfUnchanged(
          bookId: bookId, instanceId: instanceId, completedAt: completedAt, size: size)
      } catch {
        await self.logDeferredSizeFailure(bookId: bookId, error: error)
      }
    }
  }

  private func logDeferredSizeFailure(bookId: String, error: Error) {
    logger.error("❌ Failed to record downloaded size for book \(bookId): \(error)")
  }
}
