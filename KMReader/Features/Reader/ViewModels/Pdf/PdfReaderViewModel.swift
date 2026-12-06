#if os(iOS) || os(macOS)
  import Foundation
  import Observation
  import PDFKit

  @MainActor
  @Observable
  class PdfReaderViewModel {
    var isLoading: Bool = true
    var errorMessage: String?
    var loadingStage: PdfLoadingStage = .fetchingMetadata

    var downloadProgress: Double = 0.0
    var downloadBytesReceived: Int64 = 0
    var downloadBytesExpected: Int64?

    var documentURL: URL?
    var initialPageNumber: Int = 1
    var currentPageNumber: Int = 1
    var pageCount: Int = 0
    var isSearching: Bool = false
    var searchResults: [PdfSearchResult] = []
    var tableOfContents: [ReaderTOCEntry] = []

    private let incognito: Bool
    private let logger = AppLogger(.reader)

    private var bookId: String = ""
    private var downloadInfo: DownloadInfo?
    private var sessionStartPageNumber: Int?
    private var progressRecordingGate = ReaderProgressRecordingGate(wasInProgress: false)

    init(incognito: Bool) {
      self.incognito = incognito
    }

    func beginLoading() {
      isLoading = true
      errorMessage = nil
      loadingStage = .fetchingMetadata
      downloadProgress = 0.0
      downloadBytesReceived = 0
      downloadBytesExpected = nil
      documentURL = nil
      pageCount = 0
      isSearching = false
      searchResults = []
      tableOfContents = []
      sessionStartPageNumber = nil
    }

    func updateDownloadProgress(notification: Notification) {
      guard let progressKey = notification.userInfo?[DownloadProgressUserInfo.itemKey] as? String else {
        return
      }
      guard progressKey == bookId else { return }

      let expected = notification.userInfo?[DownloadProgressUserInfo.expectedKey] as? Int64
      let received = notification.userInfo?[DownloadProgressUserInfo.receivedKey] as? Int64 ?? 0

      if let expected, expected > 0 {
        updateDownloadProgress(
          Double(received) / Double(expected),
          receivedBytes: received,
          expectedBytes: expected
        )
      } else {
        updateDownloadProgress(0.0, receivedBytes: received, expectedBytes: expected)
      }
    }

    func load(book: Book) async {
      beginLoading()
      bookId = book.id
      downloadInfo = book.downloadInfo
      progressRecordingGate = ReaderProgressRecordingGate(wasInProgress: book.isInProgress)
      if book.isCompleted {
        initialPageNumber = 1
      } else {
        initialPageNumber = max(1, book.readProgress?.page ?? 1)
      }
      currentPageNumber = initialPageNumber

      do {
        guard let downloadInfo else {
          throw AppErrorType.missingRequiredData(
            message: "Missing book metadata for offline download."
          )
        }
        guard case .pdf = downloadInfo.kind else {
          throw AppErrorType.operationFailed(
            message: "This book is not a PDF file."
          )
        }

        let instanceId = AppConfig.current.instanceId
        try await ensureOfflineReady(downloadInfo: downloadInfo, instanceId: instanceId)

        var offlineURL = await BookContentStore.shared.pdfURL(
          instanceId: instanceId,
          bookId: book.id
        )
        if offlineURL == nil && !AppConfig.isOffline {
          await OfflineManager.shared.retryDownload(instanceId: instanceId, bookId: book.id)
          try await ensureOfflineReady(downloadInfo: downloadInfo, instanceId: instanceId)
          offlineURL = await BookContentStore.shared.pdfURL(
            instanceId: instanceId,
            bookId: book.id
          )
        }

        guard let offlineURL else {
          if instanceId == LocalInstance.instanceId {
            throw AppErrorType.missingRequiredData(
              message: String(localized: "This PDF could not be opened from local storage."))
          }
          throw AppErrorType.missingRequiredData(
            message: "Offline PDF file is missing. Please re-download this book."
          )
        }

        loadingStage = .preparingReader
        guard let document = PDFDocument(url: offlineURL) else {
          throw AppErrorType.operationFailed(
            message: "Unable to open downloaded PDF file."
          )
        }

        documentURL = offlineURL
        pageCount = max(0, document.pageCount)
        if pageCount > 0 {
          let clamped = max(1, min(initialPageNumber, pageCount))
          initialPageNumber = clamped
          currentPageNumber = clamped
        } else {
          initialPageNumber = 1
          currentPageNumber = 1
        }
        sessionStartPageNumber = currentPageNumber > 0 ? currentPageNumber : nil
        tableOfContents = buildTableOfContents(from: document)
        downloadProgress = 1.0
        loadingStage = .idle
        isLoading = false
      } catch is CancellationError {
        logger.debug("PDF load cancelled for book \(book.id)")
        loadingStage = .idle
        isLoading = false
      } catch {
        errorMessage = error.localizedDescription
        ErrorManager.shared.alert(error: error)
        loadingStage = .idle
        isLoading = false
        logger.error("PDF load failed for book \(book.id): \(error.localizedDescription)")
      }
    }

    func updateCurrentPage(pageNumber: Int, totalPages: Int) {
      let normalizedTotal = max(0, totalPages)
      let normalizedPage = max(1, pageNumber)

      // PDFKit may emit duplicate page-changed callbacks during mode switches.
      // Ignore no-op updates to avoid feedback loops in SwiftUI view updates.
      if pageCount == normalizedTotal, currentPageNumber == normalizedPage {
        return
      }

      pageCount = normalizedTotal
      currentPageNumber = normalizedPage

      guard !bookId.isEmpty else { return }
      guard normalizedTotal > 0 else { return }
      #if os(iOS)
        ReaderLiveActivityManager.shared.updateReadingProgress(
          ReaderLiveActivityManager.normalizedPageProgress(
            currentPage: normalizedPage,
            totalPages: normalizedTotal
          )
        )
      #endif
      guard !incognito else {
        logger.debug("⏭️ [Progress/Page] Skip PDF capture: incognito mode enabled")
        return
      }

      if sessionStartPageNumber == nil {
        sessionStartPageNumber = normalizedPage
      }
      let completed = currentPageNumber >= normalizedTotal
      let snapshotPage = currentPageNumber
      let snapshotBookId = bookId

      guard isProgressRecordingEligible(page: snapshotPage, totalPages: normalizedTotal, completed: completed)
      else {
        logger.debug(
          "⏭️ [Progress/Page] Skip PDF capture: below recording threshold, book=\(snapshotBookId), page=\(snapshotPage)"
        )
        return
      }
      progressRecordingGate.markRecorded()

      logger.debug(
        "📝 [Progress/Page] Captured from PDF reader: book=\(snapshotBookId), page=\(snapshotPage), completed=\(completed)"
      )

      Task {
        await ReaderProgressDispatchService.shared.submitPageProgress(
          bookId: snapshotBookId,
          page: snapshotPage,
          completed: completed
        )
      }
    }

    private func isProgressRecordingEligible(page: Int, totalPages: Int, completed: Bool) -> Bool {
      let startPage = sessionStartPageNumber ?? page
      return progressRecordingGate.allowsRecording(
        distance: abs(page - startPage),
        completed: completed,
        pageCount: totalPages > 0 ? totalPages : nil
      )
    }

    func flushProgress() {
      guard !bookId.isEmpty else { return }
      guard !incognito else {
        logger.debug("⏭️ [Progress/Page] Skip PDF flush: incognito mode enabled")
        return
      }

      let snapshotPage = currentPageNumber > 0 ? currentPageNumber : nil
      let snapshotCompleted: Bool? = {
        guard let snapshotPage, pageCount > 0 else { return nil }
        return snapshotPage >= pageCount
      }()
      let snapshotBookId = bookId

      if let snapshotPage {
        guard
          isProgressRecordingEligible(
            page: snapshotPage, totalPages: pageCount, completed: snapshotCompleted ?? false)
        else {
          logger.debug(
            "⏭️ [Progress/Page] Skip PDF flush: below recording threshold, book=\(snapshotBookId), page=\(snapshotPage)"
          )
          return
        }
        progressRecordingGate.markRecorded()
      }

      logger.debug(
        "🚿 [Progress/Page] Flush requested from PDF reader: book=\(snapshotBookId), hasCurrentPage=\(snapshotPage != nil)"
      )

      Task {
        await ReaderProgressDispatchService.shared.flushPageProgress(
          bookId: snapshotBookId,
          snapshotPage: snapshotPage,
          snapshotCompleted: snapshotCompleted
        )
      }
    }

    private func ensureOfflineReady(downloadInfo: DownloadInfo, instanceId: String) async throws {
      if await BookContentStore.shared.isLocallyReadable(
        instanceId: instanceId, bookId: downloadInfo.bookId)
      {
        updateDownloadProgress(1.0)
        return
      }

      if AppConfig.current.isLocal {
        let mapping = await DatabaseOperator.databaseIfConfigured()?.fetchLocalBookFile(
          instanceId: instanceId, bookId: downloadInfo.bookId)
        if let libraryId = mapping?.libraryId,
          libraryId != LocalInstance.defaultLibraryId
        {
          throw AppErrorType.operationFailed(
            message: String(
              localized: "Local book file is unavailable. Reconnect the linked folder and rescan the library."))
        }
        throw AppErrorType.fileNotFound(path: mapping?.relativePath ?? downloadInfo.bookId)
      }
      if AppConfig.isOffline {
        throw AppErrorType.networkUnavailable
      }
      guard AppConfig.capabilities.canDownload(downloadInfo.kind) else {
        throw AppErrorType.downloadPermissionRequired
      }

      loadingStage = .downloading
      updateDownloadProgress(0.0, receivedBytes: 0, expectedBytes: nil)

      let progressTask = Task { [weak self] in
        let stream = DownloadProgressTracker.shared.progressStream(for: downloadInfo.bookId)
        for await progress in stream {
          guard !Task.isCancelled, let self else { return }
          self.updateDownloadProgress(progress)
          if progress >= 1 {
            self.updateLoadingStage(.finalizingOfflineDownload)
          }
        }
      }
      defer { progressTask.cancel() }

      try await OfflineManager.shared.ensureReadableForReading(
        instanceId: instanceId, info: downloadInfo)
      updateDownloadProgress(1.0)
    }

    private func updateDownloadProgress(
      _ progress: Double,
      receivedBytes: Int64? = nil,
      expectedBytes: Int64? = nil
    ) {
      let displayProgress = ReaderLoadingProgress.displayValue(for: progress)
      let progressChanged = downloadProgress != displayProgress
      if progressChanged {
        downloadProgress = displayProgress
      }
      if receivedBytes != nil || expectedBytes != nil {
        updateDownloadBytesIfNeeded(
          received: receivedBytes ?? downloadBytesReceived,
          expected: expectedBytes,
          progressChanged: progressChanged
        )
      }
    }

    private func updateLoadingStage(_ stage: PdfLoadingStage) {
      guard loadingStage != stage else { return }
      loadingStage = stage
    }

    private func updateDownloadBytesIfNeeded(
      received: Int64,
      expected: Int64?,
      progressChanged: Bool
    ) {
      guard downloadBytesReceived != received || downloadBytesExpected != expected else { return }
      guard
        expected == nil || progressChanged || downloadBytesReceived == 0 || downloadBytesExpected != expected
      else { return }
      downloadBytesReceived = received
      downloadBytesExpected = expected
    }

    private func buildTableOfContents(from document: PDFDocument) -> [ReaderTOCEntry] {
      guard let outlineRoot = document.outlineRoot else { return [] }

      var entries: [ReaderTOCEntry] = []
      for index in 0..<outlineRoot.numberOfChildren {
        guard let child = outlineRoot.child(at: index),
          let entry = buildTOCEntry(from: child, in: document)
        else {
          continue
        }
        entries.append(entry)
      }
      return entries
    }

    private func buildTOCEntry(from outline: PDFOutline, in document: PDFDocument) -> ReaderTOCEntry? {
      var childEntries: [ReaderTOCEntry] = []
      for index in 0..<outline.numberOfChildren {
        guard let child = outline.child(at: index),
          let childEntry = buildTOCEntry(from: child, in: document)
        else {
          continue
        }
        childEntries.append(childEntry)
      }

      let ownPageIndex = pageIndex(from: outline, in: document)
      let fallbackPageIndex = childEntries.first?.pageIndex
      guard let pageIndex = ownPageIndex ?? fallbackPageIndex else { return nil }

      let trimmedLabel = outline.label?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
      let title = trimmedLabel.isEmpty ? localizedPageLabel(pageIndex + 1) : trimmedLabel
      return ReaderTOCEntry(
        title: title,
        pageIndex: pageIndex,
        children: childEntries.isEmpty ? nil : childEntries
      )
    }

    private func pageIndex(from outline: PDFOutline, in document: PDFDocument) -> Int? {
      if let destination = outline.destination,
        let page = destination.page
      {
        let index = document.index(for: page)
        guard index != NSNotFound, index >= 0, index < document.pageCount else {
          return nil
        }
        return index
      }

      if let action = outline.action as? PDFActionGoTo,
        let page = action.destination.page
      {
        let index = document.index(for: page)
        guard index != NSNotFound, index >= 0, index < document.pageCount else {
          return nil
        }
        return index
      }

      return nil
    }

    private func localizedPageLabel(_ pageNumber: Int) -> String {
      let format = String(localized: "Page %d", bundle: .main, comment: "Fallback TOC title")
      return String.localizedStringWithFormat(format, pageNumber)
    }
  }
#endif
