//
// EpubReaderViewModel.swift
//
//

#if os(iOS) || os(macOS)
  import Foundation
  import Observation
  import SwiftUI
  #if os(iOS)
    import UIKit
  #elseif os(macOS)
    import AppKit
  #endif

  @MainActor
  @Observable
  class EpubReaderViewModel: ReaderProgressOwner {
    var isLoading = true
    var errorMessage: String?
    private(set) var showsControls = false
    private(set) var bookTitle = ""
    var overlayPreferences: EpubOverlayPreferences = AppConfig.epubOverlayPreferences
    var flowStyle: EpubFlowStyle = .paged
    // Session-only engine choice that wins over the global setting, so a book
    // Core Text cannot render can be read in WebView without changing the default.
    private(set) var renderingEngineOverride: EpubRenderingEngine?
    var loadingStage: LoadingStage = .fetchingMetadata
    var downloadProgress: Double = 0.0
    var downloadBytesReceived: Int64 = 0
    var downloadBytesExpected: Int64?

    var tableOfContents: [WebPubLink] = []
    var currentChapterIndex: Int = 0
    var currentPageIndex: Int = 0
    private(set) var navigationID = UUID()
    private(set) var navigationRequest: EpubNavigationRequest?

    var targetChapterIndex: Int? { navigationRequest?.chapterIndex }
    var targetPageIndex: Int? {
      guard let request = navigationRequest else { return nil }
      if request.destination == .lastPage { return -1 }
      return request.destination.estimatedPageIndex(pageCount: chapterPageCounts[request.chapterIndex] ?? 1)
    }
    var currentLocation: WebPubLocation?
    private(set) var bookmarks: [EpubBookmark] = []
    private var bookmarkReconcileTask: Task<Void, Never>?
    // Only the latest requested reload may assign `bookmarks`, so a read that
    // started before a local write can never overwrite a newer one.
    private var bookmarkReloadID = 0
    private var committedContentLocation: WebPubPageLocation?
    var resourceRootURL: URL?
    var mediaTypesByRelativePath: [String: String] = [:]
    var publicationLanguage: String?
    /// Presents the system translation popover for CoreText text selections.
    let translationPresenter = CoreTextTranslationPresenter()
    var publicationReadingProgression: WebPubReadingProgression?

    private var bookId: String = ""
    private var instanceId: String = ""
    private var resumeBaseline: R2Progression?
    private var resumeSyncState: EpubResumeSyncState = .ready
    var remoteProgressOffer: EpubRemoteProgressOffer? {
      guard progressSource?.isOpen == true, let progression = resumeSyncState.offeredProgression,
        let chapterIndex = chapterIndexForHref(progression.locator.href)
      else { return nil }
      let deviceName = progression.device.name.trimmingCharacters(in: .whitespacesAndNewlines)
      let chapterProgress = progression.locator.locations?.progression.map(Double.init)
      let total =
        progression.locator.locations?.totalProgression.map(Double.init)
        ?? (hasFullTextWeights
          ? totalProgression(chapterIndex: chapterIndex, pageIndex: 0, chapterProgress: chapterProgress) : nil)
      return EpubRemoteProgressOffer(
        deviceName: deviceName.isEmpty ? nil : deviceName,
        modified: progression.modified,
        chapterTitle: chapterDisplayTitle(at: chapterIndex),
        totalProgression: total.map { min(max($0, 0), 1) }
      )
    }
    private var downloadInfo: DownloadInfo? = nil
    private var seriesReadingDirection: String? = nil
    private var readingOrder: [WebPubLink] = []
    private var chapterIndexByHref: [String: Int] = [:]
    private var pageCountCache: [String: Int] = [:]
    private var chapterPageCounts: [Int: Int] = [:]
    // Precomputed on preference/viewport changes so scrubbing never serializes
    // EpubThemePreferences.rawValue JSON on every frame.
    private var preferencesCacheKey = ""
    private var measuredDisplayPageCounts: [Int: Int] = [:]
    // Chapters that failed to render show a placeholder error page; they must
    // not emit reading progress until a layout succeeds again.
    private var failedChapterIndexes: Set<Int> = []
    private var chapterURLCache: [Int: URL] = [:]
    @ObservationIgnored private var resolvedChapterURLs: [Int: URL] = [:]
    private var textLengthCache: [String: Int] = [:]
    private var chapterTextWeights: [Int: Int] = [:]
    private var totalTextWeight: Int = 0
    private var hasFullTextWeights = false
    private var tocTitleByHref: [String: String] = [:]
    private var textLengthTask: Task<Void, Never>?
    // Local positions are always saved; uploads wait while a remote choice is unresolved.
    private var progressionCheckTask: Task<Void, Never>?
    private var downloadResumeTask: Task<Void, Never>?
    private var progressSession: ReaderProgressSession<EpubReadingPosition>?
    private var progressSource: ReaderProgressSource? { progressSession?.source }
    private var displayedPosition: EpubReadingPosition {
      EpubReadingPosition(chapterIndex: currentChapterIndex, pageIndex: currentPageIndex)
    }
    /// The reader reached the end page and has not left the last page since.
    /// That page's own position falls short of the end, so progress saved
    /// meanwhile has to stay at the end to keep the book finished.
    private var hasReachedEnd = false
    private let logger = AppLogger(.reader)
    private var viewportSize: CGSize = .zero
    private var lastContainerSize: CGSize = .zero
    private var chromeInsets: ReaderContainerInsets = .zero
    private var chromeLabelTopPadding: CGFloat = 0
    private var chromeLabelBottomPadding: CGFloat = 0
    private var preferences: EpubThemePreferences = .init()
    private var theme: ReaderTheme = .lightSepia

    let incognito: Bool

    init(incognito: Bool) {
      self.incognito = incognito
    }

    func updateDownloadProgress(notification: Notification) {
      guard let progressKey = notification.userInfo?[DownloadProgressUserInfo.itemKey] as? String else { return }
      guard progressKey == self.bookId else { return }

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

    func applyPreferences(_ prefs: EpubThemePreferences, colorScheme: ColorScheme) {
      if preferences != prefs || theme != prefs.resolvedTheme(for: colorScheme) { restoreSearchLocation() }
      preferences = prefs
      theme = prefs.resolvedTheme(for: colorScheme)
      preferencesCacheKey = "\(prefs.rawValue)|\(theme.rawValue)"

      if !readingOrder.isEmpty, viewportSize.width > 0 {
        refreshChapterPageCounts(keepingCurrent: true)
      }
    }

    func updateViewport(size: CGSize) {
      lastContainerSize = size
      let containerInsets = containerInsetsForLabels()
      let adjustedWidth = size.width - containerInsets.left - containerInsets.right
      let adjustedHeight = size.height - containerInsets.top - containerInsets.bottom
      let normalized = CGSize(width: floor(adjustedWidth), height: floor(adjustedHeight))
      guard normalized.width > 0, normalized.height > 0 else { return }
      guard normalized != viewportSize else { return }
      restoreSearchLocation()
      viewportSize = normalized

      if !readingOrder.isEmpty {
        refreshChapterPageCounts(keepingCurrent: true)
      }
    }

    func updateChromeInsets(
      top: CGFloat,
      bottom: CGFloat,
      labelTopPadding: CGFloat,
      labelBottomPadding: CGFloat
    ) {
      chromeLabelTopPadding = labelTopPadding
      chromeLabelBottomPadding = labelBottomPadding
      let insets = ReaderContainerInsets(top: top, left: 0, bottom: bottom, right: 0)
      guard chromeInsets != insets else { return }
      chromeInsets = insets
      updateViewport(size: lastContainerSize)
    }

    func beginLoading() {
      isLoading = true
      errorMessage = nil
      loadingStage = .fetchingMetadata
      downloadProgress = 0.0
      downloadBytesReceived = 0
      downloadBytesExpected = nil
    }

    func updateBookTitle(_ title: String) {
      bookTitle = title
    }

    func load(book: Book, seriesReadingDirection: String? = nil) async {
      bookTitle = book.metadata.title
      downloadInfo = book.downloadInfo
      self.seriesReadingDirection = seriesReadingDirection
      await load(bookId: book.id)
    }

    private func load(bookId: String) async {
      closeProgress()

      let loadID = navigationID
      let instanceId = AppConfig.current.instanceId
      func ownsLoad() -> Bool {
        !Task.isCancelled && navigationID == loadID && AppConfig.current.instanceId == instanceId
      }
      self.bookId = bookId
      self.instanceId = instanceId
      resumeBaseline = nil
      isLoading = true
      errorMessage = nil
      loadingStage = .fetchingMetadata
      downloadProgress = 0.0
      downloadBytesReceived = 0
      downloadBytesExpected = nil
      tableOfContents = []
      chapterIndexByHref = [:]
      currentChapterIndex = 0
      currentPageIndex = 0
      navigationRequest = nil
      currentLocation = nil
      resourceRootURL = nil
      mediaTypesByRelativePath = [:]
      publicationLanguage = nil
      publicationReadingProgression = nil
      chapterPageCounts = [:]
      measuredDisplayPageCounts = [:]
      scrubBoundaryChapterIndexes = []
      chapterURLCache = [:]
      resolvedChapterURLs = [:]
      textLengthCache = [:]
      chapterTextWeights = [:]
      totalTextWeight = 0
      hasFullTextWeights = false
      tocTitleByHref = [:]
      textLengthTask?.cancel()
      textLengthTask = nil
      bookmarkReconcileTask?.cancel()
      bookmarkReconcileTask = nil
      bookmarkReloadID += 1
      positionBackStack = []
      bookmarks = []
      committedContentLocation = nil
      footnoteProbeToken = nil
      footnote = nil
      #if os(iOS)
        viewingImage = nil
      #endif
      endPagePreviousBook = nil
      endPageNextBook = nil
      hasReachedEnd = false

      do {
        logger.debug("WebPub load started for bookId=\(bookId)")

        guard let downloadInfo = downloadInfo else {
          throw AppErrorType.missingRequiredData(
            message: "Missing book metadata for offline download."
          )
        }
        try await ensureOfflineReady(downloadInfo: downloadInfo, instanceId: instanceId)
        guard ownsLoad() else { return }
        loadingStage = .preparingOfflineResources
        _ = try await BookContentStore.shared.prepareWebPubIfNeeded(
          instanceId: instanceId,
          info: downloadInfo
        )
        loadingStage = .preparingReader

        guard
          let database = await DatabaseOperator.databaseIfConfigured(),
          let manifest = await database.fetchWebPubManifest(bookId: bookId)
        else {
          throw AppErrorType.unknown(message: offlineEpubRecoveryMessage())
        }
        guard ownsLoad() else { return }
        logger.debug("WebPub manifest loaded from offline storage")
        publicationLanguage = manifest.metadata?.language
        publicationReadingProgression =
          WebPubReadingProgression(seriesReadingDirection: seriesReadingDirection)
          ?? manifest.metadata?.readingProgression

        guard
          let offlineRoot = await BookContentStore.shared.webPubRootURL(
            instanceId: instanceId,
            bookId: bookId
          )
        else {
          throw AppErrorType.unknown(message: offlineEpubRecoveryMessage())
        }

        guard ownsLoad() else { return }
        downloadProgress = 1.0
        loadingStage = .preparingReader
        readingOrder = manifest.readingOrder
        chapterIndexByHref = [:]
        for (index, link) in readingOrder.enumerated() {
          let key = Self.normalizedHref(link.href ?? "")
          if chapterIndexByHref[key] == nil { chapterIndexByHref[key] = index }
        }
        tableOfContents = manifest.toc.isEmpty ? manifest.readingOrder : manifest.toc
        tocTitleByHref = buildTOCTitleMap(from: tableOfContents)
        scrubBoundaryChapterIndexes = resolveScrubBoundaryChapterIndexes()

        resourceRootURL = offlineRoot
        mediaTypesByRelativePath = Self.mediaTypeMap(from: manifest)
        loadTextLengthCache()
        loadPageCountCache()
        cacheChapterURLs()

        if !incognito {
          await reloadBookmarks(database: database, instanceId: instanceId, bookId: bookId)
          guard ownsLoad() else {
            return
          }
          // Local rows are already on screen; the server list reconciles in
          // the background, so a slow server never delays the first page.
          requestBookmarkReconcile(instanceId: instanceId, bookId: bookId)
        }

        let opening = try await database.openReadingPosition(instanceId: instanceId, bookId: bookId)
        guard ownsLoad() else { return }
        progressSession = ReaderProgressSession(opening)
        var savedProgression: R2Progression?
        if opening.progress?.completed != true, !incognito {
          let source = opening.source
          let local = try await database.fetchLocalEpubProgression(instanceId: instanceId, bookId: bookId)
          let cached = await database.fetchBookEpubProgression(bookId: bookId, instanceId: instanceId)
          guard ownsLoad() else { return }
          savedProgression = local ?? cached
          if let candidate = savedProgression, !canRestore(candidate) { savedProgression = nil }
          resumeBaseline = savedProgression
          if AppConfig.isOffline {
            resumeSyncState = .ready
            await ReaderProgressDispatchService.shared.resumeEpubSynchronization(source: source)
          } else if savedProgression != nil {
            resumeSyncState = .checking
            checkRemoteProgression(opening)
          } else {
            let result = await remoteProgression(for: opening)
            guard ownsLoad() else { return }
            switch result {
            case .available(let progression) where canRestore(progression):
              savedProgression = progression
              resumeBaseline = progression
            case .available, .missing, .superseded:
              break
            case .failed:
              notifyRemoteProgressionCheckFailed()
            }
          }
        }
        guard ownsLoad() else { return }

        if let savedProgression, progressSource?.isOpen == true {
          logger.debug(
            "Fetched saved progression: href=\(savedProgression.locator.href), progression=\(savedProgression.locator.locations?.progression ?? 0)"
          )
          if let chapterIndex = chapterIndexForHref(savedProgression.locator.href) {
            logger.debug("Matched progression to chapterIndex=\(chapterIndex)")
            navigationRequest = EpubNavigationRequest(
              id: navigationID, chapterIndex: chapterIndex,
              destination: .fraction(min(max(Double(savedProgression.locator.locations?.progression ?? 0), 0), 1))
            )
          } else {
            logger.debug("Failed to match progression href to any chapter in readingOrder")
          }
        }

        refreshChapterPageCounts(keepingCurrent: false)
        refreshChapterTextWeights()

        if let navigation = navigationRequest {
          let chapterIndex = navigation.chapterIndex
          let pageCount = chapterPageCounts[chapterIndex] ?? 1
          let pageIndex = navigation.destination.pageIndex(pageCount: pageCount)
          currentChapterIndex = chapterIndex
          currentPageIndex = pageIndex
        } else if !readingOrder.isEmpty {
          currentChapterIndex = 0
          currentPageIndex = 0
          navigationRequest = EpubNavigationRequest(id: navigationID, chapterIndex: 0, destination: .page(0))
        }

        updateLocation(chapterIndex: currentChapterIndex, pageIndex: currentPageIndex)

        loadingStage = .idle
        isLoading = false
        logger.debug("WebPub load ready")

      } catch is CancellationError {
        logger.debug("WebPub load cancelled")
        let status = await OfflineManager.shared.getDownloadStatus(bookId: bookId)
        guard ownsLoad() else { return }
        if case .pending = status {
          loadingStage = .downloading
          isLoading = true
          errorMessage = nil
          downloadResumeTask = Task { [weak self] in
            await self?.waitForDownloadAndReload(bookId: bookId)
          }
          return
        }

        loadingStage = .idle
        isLoading = false
      } catch {
        guard ownsLoad() else { return }
        let message = error.diagnosticDescription
        errorMessage = message
        loadingStage = .idle
        isLoading = false
        logger.error("WebPub load failed for book \(bookId): \(error.diagnosticDescription)")
      }
    }

    private static func mediaTypeMap(from manifest: WebPubPublication) -> [String: String] {
      var map: [String: String] = [:]

      func collect(_ links: [WebPubLink]) {
        for link in links {
          if let href = link.href {
            let normalized = normalizedHref(href)
            if let safePath = EpubResourceSafeRelativePath(normalized), let type = link.type {
              map[safePath] = type
            }
          }
          if let children = link.children {
            collect(children)
          }
        }
      }

      collect(manifest.readingOrder)
      collect(manifest.resources)
      collect(manifest.images)
      collect(manifest.links)
      collect(manifest.toc)
      collect(manifest.pageList)
      collect(manifest.landmarks)
      return map
    }

    private func ensureOfflineReady(
      downloadInfo: DownloadInfo,
      instanceId: String
    ) async throws {
      let status = await OfflineManager.shared.getDownloadStatus(bookId: downloadInfo.bookId)
      if case .downloaded = status {
        return
      }
      if await BookContentStore.shared.isLocallyReadable(
        instanceId: instanceId, bookId: downloadInfo.bookId)
      {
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

    private func waitForDownloadAndReload(bookId: String) async {
      guard let downloadInfo, downloadInfo.bookId == bookId else {
        errorMessage =
          AppErrorType.missingRequiredData(
            message: "Missing book metadata for offline download."
          ).localizedDescription
        loadingStage = .idle
        isLoading = false
        return
      }
      let instanceId = AppConfig.current.instanceId
      do {
        try await ensureOfflineReady(downloadInfo: downloadInfo, instanceId: instanceId)
        try Task.checkCancellation()
        downloadResumeTask = nil
        await load(bookId: bookId)
      } catch is CancellationError {
        return
      } catch {
        errorMessage = error.localizedDescription
        loadingStage = .idle
        isLoading = false
      }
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

    private func updateLoadingStage(_ stage: LoadingStage) {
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

    func goToNextPage(_ input: ReaderNavigationAction) {
      guard !readingOrder.isEmpty else { return }
      let pageCount = chapterPageCount(at: currentChapterIndex) ?? 1
      if currentPageIndex + 1 < pageCount {
        navigateToPage(chapterIndex: currentChapterIndex, pageIndex: currentPageIndex + 1, input: input)
      } else if currentChapterIndex + 1 < chapterCount {
        navigateToPage(chapterIndex: currentChapterIndex + 1, pageIndex: 0, input: input)
      }
    }

    func goToPreviousPage(_ input: ReaderNavigationAction) {
      guard !readingOrder.isEmpty else { return }
      if currentPageIndex > 0 {
        navigateToPage(chapterIndex: currentChapterIndex, pageIndex: currentPageIndex - 1, input: input)
      } else if currentChapterIndex > 0 {
        let previousChapterIndex = currentChapterIndex - 1
        navigateToPage(chapterIndex: previousChapterIndex, pageIndex: -1, input: input)
      }
    }

    func goToChapter(link: WebPubLink) {
      guard let href = link.href, let chapterIndex = chapterIndexForHref(href) else { return }
      if chapterIndex != currentChapterIndex || currentPageIndex != 0 {
        recordCurrentPositionForReturn()
      }
      navigateToPage(chapterIndex: chapterIndex, pageIndex: 0, input: ReaderNavigationAction())
    }

    // MARK: - End Page Adjacent Books

    /// Previous/next sibling in the book's series (or read list), for the
    /// end-page continuation cards.
    private(set) var endPagePreviousBook: Book?
    private(set) var endPageNextBook: Book?

    func loadEndPageAdjacentBooks(bookId: String, readListId: String?) async {
      let instanceId = AppConfig.current.instanceId
      let books = await ReaderContentService().resolveAdjacentBooks(for: bookId, readListId: readListId)
      guard !Task.isCancelled, self.bookId == bookId, AppConfig.current.instanceId == instanceId else { return }
      endPagePreviousBook = books.previous
      endPageNextBook = books.next
    }

    func navigateToURL(_ url: URL, input: ReaderNavigationAction = ReaderNavigationAction()) {
      guard let chapterIndex = chapterIndex(for: url) else { return }
      guard let fragment = url.fragment, !fragment.isEmpty else {
        navigateToChapterLink(chapterIndex: chapterIndex, fragment: nil, input: input)
        return
      }
      // A fragment link may point at a footnote; whether it does can only be
      // read from the target document, so navigation waits for that probe.
      beginFootnoteProbe(chapterIndex: chapterIndex, fragment: fragment, input: input)
    }

    private func chapterIndex(for url: URL) -> Int? {
      guard let rootURL = resourceRootURL else { return nil }
      let url = url.absoluteURL
      let resourceURL: URL?
      if url.isFileURL {
        resourceURL = EpubResourceScheme.url(for: url, rootURL: rootURL)
      } else if let path = EpubResourceScheme.relativePath(from: url) {
        resourceURL = EpubResourceScheme.url(forRelativePath: path)
      } else {
        return nil
      }
      guard let resourceURL else { return nil }
      return readingOrder.indices.first { index in
        guard let href = readingOrder[index].href else { return false }
        let canonical = chapterURLCache[index].flatMap { EpubResourceScheme.url(for: $0, rootURL: rootURL) }
        let legacy = BookStorageLayout.legacyWebPubResourceURL(root: rootURL, href: href)
        return canonical == resourceURL || EpubResourceScheme.url(for: legacy, rootURL: rootURL) == resourceURL
      }
    }

    private func navigateToChapterLink(chapterIndex: Int, fragment: String?, input: ReaderNavigationAction) {
      if chapterIndex == currentChapterIndex, fragment == nil || fragment?.isEmpty == true {
        if currentPageIndex != 0 {
          recordCurrentPositionForReturn()
        }
        navigateToPage(chapterIndex: chapterIndex, pageIndex: 0, input: input)
        return
      }
      recordCurrentPositionForReturn()
      requestNavigation(
        chapterIndex: chapterIndex,
        destination: fragment.flatMap { $0.isEmpty ? nil : .anchor(.fragment($0)) } ?? .page(0),
        origin: .navigation(input)
      )
    }

    // MARK: - Position back stack

    private static let positionBackStackLimit = 50

    /// Origin positions of explicit jumps (progress scrubbing, TOC, bookmarks,
    /// and in-book links), so the reader can return with one tap. Ordinary page
    /// turns never push onto this stack.
    private(set) var positionBackStack: [(chapterIndex: Int, pageIndex: Int)] = []

    var canReturnToPreviousPosition: Bool { !positionBackStack.isEmpty }

    private func recordCurrentPositionForReturn() {
      guard !readingOrder.isEmpty else { return }
      let position = (chapterIndex: currentChapterIndex, pageIndex: currentPageIndex)
      if let last = positionBackStack.last,
        last.chapterIndex == position.chapterIndex, last.pageIndex == position.pageIndex
      {
        return
      }
      positionBackStack.append(position)
      if positionBackStack.count > Self.positionBackStackLimit {
        positionBackStack.removeFirst(positionBackStack.count - Self.positionBackStackLimit)
      }
    }

    func returnToPreviousPosition() {
      guard let entry = positionBackStack.popLast() else { return }
      navigateToPage(chapterIndex: entry.chapterIndex, pageIndex: entry.pageIndex, input: ReaderNavigationAction())
    }

    func navigationRequiresFullExtent(for chapterIndex: Int) -> Bool {
      navigationRequest?.chapterIndex == chapterIndex && navigationRequest?.destination.requiresFullExtent == true
    }

    func pendingAnchorNavigation(for chapterIndex: Int) -> EpubAnchorNavigation? {
      guard let request = navigationRequest, request.chapterIndex == chapterIndex,
        case .anchor(let anchor) = request.destination
      else { return nil }
      return EpubAnchorNavigation(id: request.id, chapterIndex: chapterIndex, anchor: anchor)
    }

    private var committedSearchLocation: (chapterIndex: Int, location: EpubTextLocation)?

    func restoreSearchLocation() {
      guard navigationRequest == nil, let committedSearchLocation else { return }
      requestNavigation(
        chapterIndex: committedSearchLocation.chapterIndex,
        destination: .anchor(.text(committedSearchLocation.location)), origin: .layout)
    }

    var searchableChapters: [EpubSearchChapter] {
      readingOrder.indices.compactMap { index in
        guard let url = chapterURL(at: index) else { return nil }
        return EpubSearchChapter(
          index: index, title: inheritedChapterTitle(at: index) ?? String(localized: "Chapter \(index + 1)"), url: url)
      }
    }

    func goToSearchResult(_ result: EpubSearchResult) {
      recordCurrentPositionForReturn()
      requestNavigation(chapterIndex: result.chapterIndex, destination: .anchor(.text(result.location)), origin: .input)
    }

    // MARK: - Bookmarks

    // Retain the accepted layout's count: pagination caches can contain estimates
    // or change before the new position has landed.
    private var bookmarkLocation: WebPubPageLocation? {
      guard !incognito, !isLoading, errorMessage == nil, navigationRequest == nil,
        !failedChapterIndexes.contains(currentChapterIndex),
        let location = committedContentLocation,
        location.chapterIndex == currentChapterIndex, location.pageIndex == currentPageIndex
      else { return nil }
      return location
    }

    var canToggleBookmark: Bool { bookmarkLocation != nil }

    var currentBookmark: EpubBookmark? {
      guard let location = bookmarkLocation else { return nil }
      return bookmarks.first {
        bookmarkChapterIndex($0) == currentChapterIndex
          && $0.pageIndex(pageCount: location.pageCount) == location.pageIndex
      }
    }

    var isCurrentPositionBookmarked: Bool { currentBookmark != nil }

    func toggleBookmark() async {
      guard let location = bookmarkLocation else { return }
      let bookId = self.bookId
      let instanceId = AppConfig.current.instanceId
      guard let database = await DatabaseOperator.databaseIfConfigured(),
        self.bookId == bookId, AppConfig.current.instanceId == instanceId,
        bookmarkLocation == location
      else { return }
      if let existing = currentBookmark {
        await removeBookmark(existing, database: database, instanceId: instanceId)
        return
      }
      let fraction = (Double(location.pageIndex) + 0.5) / Double(location.pageCount)
      let pageStartFraction = Double(location.pageIndex) / Double(location.pageCount)
      let now = Date()
      let bookmark = EpubBookmark(
        instanceId: instanceId,
        bookId: bookId,
        chapterIndex: location.chapterIndex,
        chapterHref: location.href,
        chapterFraction: fraction,
        totalProgression: totalProgression(location: location, chapterProgress: pageStartFraction) ?? 0,
        chapterTitle: location.title,
        createdAt: now,
        modifiedAt: now
      )
      do {
        try await database.saveEpubBookmark(
          bookmark, enqueueRemote: usesRemoteBookmarks(instanceId: instanceId))
        logger.debug("Saved EPUB bookmark for chapter \(bookmark.chapterIndex)")
        await reloadBookmarks(database: database, instanceId: instanceId, bookId: bookId)
        requestBookmarkReconcile(instanceId: instanceId, bookId: bookId)
      } catch {
        logger.error("Failed to save EPUB bookmark: \(error)")
      }
    }

    func deleteBookmark(_ bookmark: EpubBookmark) async {
      guard !incognito else { return }
      guard let database = await DatabaseOperator.databaseIfConfigured() else { return }
      await removeBookmark(bookmark, database: database, instanceId: AppConfig.current.instanceId)
    }

    func goToBookmark(_ bookmark: EpubBookmark) {
      guard let chapterIndex = bookmarkChapterIndex(bookmark) else { return }
      let fraction = min(max(bookmark.chapterFraction, 0), 1)
      let destination = EpubNavigationDestination.fraction(fraction)
      if chapterIndex != currentChapterIndex
        || destination.pageIndex(pageCount: chapterPageCount(at: chapterIndex) ?? 1) != currentPageIndex
      {
        recordCurrentPositionForReturn()
      }
      requestNavigation(chapterIndex: chapterIndex, destination: destination, origin: .input)
    }

    private func removeBookmark(
      _ bookmark: EpubBookmark,
      database: DatabaseOperator,
      instanceId: String
    ) async {
      do {
        try await database.deleteEpubBookmark(
          bookmark, enqueueRemote: usesRemoteBookmarks(instanceId: instanceId))
        await reloadBookmarks(database: database, instanceId: instanceId, bookId: bookmark.bookId)
        requestBookmarkReconcile(instanceId: instanceId, bookId: bookmark.bookId)
      } catch {
        logger.error("Failed to delete EPUB bookmark: \(error)")
      }
    }

    /// Reloads the in-memory list from the local cache after a write or a
    /// remote reconcile; only the newest request may land.
    private func reloadBookmarks(database: DatabaseOperator, instanceId: String, bookId: String) async {
      guard !incognito else { return }
      bookmarkReloadID += 1
      let reloadID = bookmarkReloadID
      guard
        let stored = try? await database.fetchEpubBookmarks(
          instanceId: instanceId,
          bookId: bookId
        )
      else { return }
      guard reloadID == bookmarkReloadID, !incognito,
        self.bookId == bookId, AppConfig.current.instanceId == instanceId
      else { return }
      bookmarks = stored
    }

    // MARK: - Remote bookmark sync

    /// The server owns the list only on an instance that advertises the
    /// capability; every other server keeps the local-only behaviour.
    private func usesRemoteBookmarks(instanceId: String) -> Bool {
      AppConfig.current.instanceId == instanceId
        && AppConfig.capabilities.supports(.epubBookmarks)
    }

    private func requestBookmarkReconcile(instanceId: String, bookId: String) {
      guard !incognito, usesRemoteBookmarks(instanceId: instanceId) else { return }
      Task {
        await EpubBookmarkSyncService.shared.reconcile(instanceId: instanceId, bookId: bookId)
      }
    }

    func handleBookmarksDidChange(_ notification: Notification) {
      let instanceId = self.instanceId
      guard !incognito,
        let changedInstance = notification.userInfo?["instanceId"] as? String,
        let changedBook = notification.userInfo?["bookId"] as? String,
        changedBook == bookId, changedInstance == instanceId,
        AppConfig.current.instanceId == instanceId
      else { return }
      Task {
        guard let database = await DatabaseOperator.databaseIfConfigured() else { return }
        await reloadBookmarks(database: database, instanceId: instanceId, bookId: changedBook)
      }
    }

    /// kmrs reports bookmark changes as ids and a timestamp only. Events already
    /// reflected in the cache (including echoes of this device's own writes) are
    /// ignored; anything else debounces into one reconcile for the open book.
    func handleSSEEvent(_ info: SSEEventInfo) {
      guard !incognito, info.type.isEpubBookmarkChange, usesRemoteBookmarks(instanceId: instanceId)
      else { return }
      guard let payload = info.data.data(using: .utf8),
        let change = try? JSONDecoder().decode(EpubBookmarkSSEDto.self, from: payload),
        change.bookId == bookId, AppConfig.current.instanceId == instanceId,
        !isBookmarkEventAlreadyApplied(change, type: info.type)
      else { return }

      let instanceId = self.instanceId
      bookmarkReconcileTask?.cancel()
      bookmarkReconcileTask = Task {
        try? await Task.sleep(for: .milliseconds(400))
        guard !Task.isCancelled else { return }
        await EpubBookmarkSyncService.shared.reconcile(instanceId: instanceId, bookId: change.bookId)
      }
    }

    private func isBookmarkEventAlreadyApplied(_ change: EpubBookmarkSSEDto, type: SSEEventType) -> Bool {
      guard let bookmarkId = UUID(uuidString: change.bookmarkId) else { return false }
      if type == .epubBookmarkDeleted {
        return !bookmarks.contains { $0.id == bookmarkId }
      }
      guard let modifiedAt = change.modifiedAt,
        let cached = bookmarks.first(where: { $0.id == bookmarkId })
      else { return false }
      return cached.modifiedAt >= modifiedAt
    }

    /// Chapters are matched by href when the stored index no longer points at
    /// the same chapter (manifest revisions, href normalisation).
    private func bookmarkChapterIndex(_ bookmark: EpubBookmark) -> Int? {
      let index = bookmark.chapterIndex
      if readingOrder.indices.contains(index),
        let href = readingOrder[index].href,
        Self.normalizedHref(href) == Self.normalizedHref(bookmark.chapterHref)
      {
        return index
      }
      return chapterIndexForHref(bookmark.chapterHref)
    }

    // MARK: - Image viewer

    #if os(iOS)
      /// Full-screen viewer for a long-pressed page image. Presentation-only,
      /// like the note bubble: the target belongs to the chapter on screen, so
      /// any position change or reload closes it.
      var viewingImage: EpubImageTarget?

      func presentImageViewer(_ target: EpubImageTarget) {
        guard target.chapterIndex == currentChapterIndex else { return }
        viewingImage = target
      }

      func closeImageViewer() {
        viewingImage = nil
      }
    #endif

    // MARK: - Footnotes

    /// Note preview for the reference the reader just tapped, when the link
    /// target turned out to be a footnote or endnote.
    private(set) var footnote: EpubFootnote?

    /// Identifies the newest probe, so a probe that finishes late cannot
    /// override the preview or the jump a newer tap already produced.
    private var footnoteProbeToken: UUID?

    func dismissFootnote() {
      footnoteProbeToken = nil
      footnote = nil
    }

    /// Follows a link inside a note, closing the preview first.
    func followFootnoteLink(_ url: URL) {
      dismissFootnote()
      navigateToURL(url)
    }

    /// Jumps to the note itself, for previews that had to truncate their body.
    func revealFootnote(_ footnote: EpubFootnote) {
      guard let url = URL(string: footnote.href), let chapterIndex = chapterIndex(for: url) else {
        dismissFootnote()
        return
      }
      dismissFootnote()
      navigateToChapterLink(chapterIndex: chapterIndex, fragment: footnote.fragment, input: ReaderNavigationAction())
    }

    private func beginFootnoteProbe(chapterIndex: Int, fragment: String, input: ReaderNavigationAction) {
      guard let chapterURL = chapterURL(at: chapterIndex), let resourceRootURL else {
        navigateToChapterLink(chapterIndex: chapterIndex, fragment: fragment, input: input)
        return
      }
      let token = UUID()
      footnoteProbeToken = token
      footnote = nil

      let documentResourceURL = EpubResourceScheme.url(for: chapterURL, rootURL: resourceRootURL) ?? chapterURL
      let bookId = self.bookId
      let instanceId = AppConfig.current.instanceId

      Task { [weak self] in
        let note = await Self.loadFootnote(
          documentFileURL: chapterURL,
          documentResourceURL: documentResourceURL,
          rootURL: resourceRootURL,
          fragment: fragment
        )
        guard let self, !Task.isCancelled, self.bookId == bookId,
          AppConfig.current.instanceId == instanceId, self.footnoteProbeToken == token
        else {
          return
        }
        self.footnoteProbeToken = nil
        if let note, note.isRenderable {
          self.footnote = note
        } else {
          self.navigateToChapterLink(chapterIndex: chapterIndex, fragment: fragment, input: input)
        }
      }
    }

    nonisolated private static func loadFootnote(
      documentFileURL: URL,
      documentResourceURL: URL,
      rootURL: URL,
      fragment: String
    ) async -> EpubFootnote? {
      await Task.detached(priority: .userInitiated) {
        EpubFootnoteExtractor.footnote(
          documentFileURL: documentFileURL,
          documentResourceURL: documentResourceURL,
          rootURL: rootURL,
          fragment: fragment
        )
      }.value
    }

    private func recordPosition() {
      guard navigationRequest == nil else { return }
      let chapterIndex = currentChapterIndex
      let pageIndex = currentPageIndex
      guard currentLocation != nil else {
        logger.debug("⏭️ [Progress/Epub] Skip capture: current location unavailable")
        return
      }

      guard !incognito else {
        logger.debug("⏭️ [Progress/Epub] Skip capture: incognito mode enabled")
        return
      }
      guard !bookId.isEmpty else {
        logger.warning("⚠️ [Progress/Epub] Skip capture: missing book ID")
        return
      }
      guard !failedChapterIndexes.contains(chapterIndex) else {
        logger.debug(
          "⏭️ [Progress/Epub] Skip capture: chapter failed to render, book=\(bookId), chapterIndex=\(chapterIndex)"
        )
        return
      }

      guard admitProgressRecording(chapterIndex: chapterIndex, pageIndex: pageIndex) else {
        logger.debug(
          "⏭️ [Progress/Epub] Skip capture: below recording threshold, book=\(bookId), chapterIndex=\(chapterIndex), pageIndex=\(pageIndex)"
        )
        return
      }

      logger.debug(
        "📝 [Progress/Epub] Captured from page change: book=\(bookId), chapterIndex=\(chapterIndex), pageIndex=\(pageIndex)"
      )

      updateProgression(chapterIndex: chapterIndex, pageIndex: pageIndex)
    }

    func closeProgress() {
      navigationID = UUID()
      progressSession?.close()
      progressionCheckTask?.cancel()
      downloadResumeTask?.cancel()
      downloadResumeTask = nil
      progressionCheckTask = nil
      progressSession = nil
      resumeSyncState = .ready
    }

    @discardableResult
    func flushProgress() -> Task<Void, Never>? {
      progressSession?.pendingSave
    }

    private func beginNavigation(_ action: ReaderNavigationAction, from departure: EpubReadingPosition) -> Bool {
      guard let session = progressSession else { return false }
      let previous = session.source
      guard session.beginNavigation(action, from: departure) else { return false }
      if previous !== session.source {
        progressionCheckTask?.cancel()
        resumeSyncState = .ready
        hasReachedEnd = false
      }
      return true
    }

    var chapterCount: Int {
      readingOrder.count
    }

    private func admitProgressRecording(chapterIndex: Int, pageIndex: Int) -> Bool {
      // Both ends of the distance use the current chapter page counts.
      guard let session = progressSession, let start = session.start else { return false }
      let distance = abs(
        (pageOffsetBeforeChapter(chapterIndex) + pageIndex)
          - (pageOffsetBeforeChapter(start.chapterIndex) + start.pageIndex)
      )
      let totalPages = totalPageCount()
      return session.admit(
        distance: distance,
        completed: isLastPage(chapterIndex: chapterIndex, pageIndex: pageIndex),
        pageCount: totalPages > 0 ? totalPages : nil
      )
    }

    var hasContent: Bool {
      !readingOrder.isEmpty
    }

    func lastPagePosition() -> (chapterIndex: Int, pageIndex: Int)? {
      guard !readingOrder.isEmpty else { return nil }
      let lastChapterIndex = readingOrder.count - 1
      let pageCount = chapterPageCount(at: lastChapterIndex) ?? 1
      return (lastChapterIndex, max(0, pageCount - 1))
    }

    private func isLastPage(chapterIndex: Int, pageIndex: Int) -> Bool {
      guard let lastPosition = lastPagePosition() else { return false }
      return chapterIndex >= lastPosition.chapterIndex && pageIndex >= lastPosition.pageIndex
    }

    /// Whether the reader has genuinely landed on a readable final page, so the end
    /// page may open and the book may be recorded as finished. A failed last chapter
    /// renders an error placeholder, not an ending.
    var canFinishBook: Bool {
      guard navigationRequest == nil, let lastPosition = lastPagePosition() else { return false }
      return !failedChapterIndexes.contains(lastPosition.chapterIndex)
    }

    func commitCompletion(_ input: ReaderNavigationAction) {
      guard !incognito else {
        logger.debug("⏭️ [Progress/Epub] Skip end sync: incognito mode enabled")
        return
      }
      guard !bookId.isEmpty else {
        logger.warning("⚠️ [Progress/Epub] Skip end sync: missing book ID")
        return
      }
      guard let lastPosition = lastPagePosition() else {
        logger.debug("⏭️ [Progress/Epub] Skip end sync: last page position unavailable")
        return
      }
      guard !failedChapterIndexes.contains(lastPosition.chapterIndex) else {
        logger.debug("⏭️ [Progress/Epub] Skip end sync: last chapter failed to render")
        return
      }

      logger.debug(
        "🏁 [Progress/Epub] Trigger end sync: book=\(bookId), chapterIndex=\(lastPosition.chapterIndex), pageIndex=\(lastPosition.pageIndex)"
      )
      updateLocation(chapterIndex: lastPosition.chapterIndex, pageIndex: lastPosition.pageIndex)
      guard beginNavigation(input, from: displayedPosition), !hasReachedEnd else { return }
      progressSession?.choose(displayedPosition)
      hasReachedEnd = true
      updateProgression(chapterIndex: lastPosition.chapterIndex, pageIndex: lastPosition.pageIndex)
    }

    func pageLocation(chapterIndex: Int, pageIndex: Int) -> WebPubPageLocation? {
      guard chapterIndex >= 0, chapterIndex < readingOrder.count else { return nil }
      let pageCount = max(1, chapterPageCounts[chapterIndex] ?? 1)
      guard pageIndex >= 0, pageIndex < pageCount else { return nil }
      guard let cachedURL = chapterURL(at: chapterIndex) else { return nil }

      let link = readingOrder[chapterIndex]
      guard let href = link.href else { return nil }
      let title = inheritedChapterTitle(at: chapterIndex)

      return WebPubPageLocation(
        href: href,
        title: title,
        type: link.type,
        chapterIndex: chapterIndex,
        pageIndex: pageIndex,
        pageCount: pageCount,
        url: cachedURL
      )
    }

    func chapterURL(at index: Int) -> URL? {
      if let resolved = resolvedChapterURLs[index] { return resolved }
      guard let root = resourceRootURL, readingOrder.indices.contains(index),
        let href = readingOrder[index].href
      else { return nil }
      let resolved = BookStorageLayout.resolvedWebPubResourceURL(root: root, href: href)
      resolvedChapterURLs[index] = resolved
      return resolved
    }

    func chapterMediaType(at index: Int) -> String? {
      guard index >= 0, index < readingOrder.count else { return nil }
      return readingOrder[index].type
    }

    func chapterPageCount(at index: Int) -> Int? {
      chapterPageCounts[index]
    }

    var resolvedViewportSize: CGSize? {
      viewportSize.width > 0 && viewportSize.height > 0 ? viewportSize : nil
    }

    func requestedProgression(for chapterIndex: Int) -> Double? {
      guard let request = navigationRequest, request.chapterIndex == chapterIndex,
        case .fraction(let value) = request.destination
      else { return nil }
      return value
    }

    func updateChapterPageCount(_ pageCount: Int, for chapterIndex: Int, persists: Bool = true) {
      guard chapterIndex >= 0, chapterIndex < readingOrder.count else { return }
      // A produced page count means the chapter laid out successfully.
      failedChapterIndexes.remove(chapterIndex)
      let normalizedCount = max(1, pageCount)

      chapterPageCounts[chapterIndex] = normalizedCount

      normalizeCurrentPosition(adjustPageCount: false)
      updateLocation(chapterIndex: currentChapterIndex, pageIndex: currentPageIndex)

      // Only fully measured layouts feed the persisted page-count cache; virtual
      // counts from incrementally laid-out scrolled chapters stay in memory.
      guard persists else { return }
      let effectiveViewport = viewportSize.width > 0 ? viewportSize : Self.defaultViewportSize
      guard let href = readingOrder[chapterIndex].href else { return }
      let cacheKey = pageCountCacheKey(for: href, viewport: effectiveViewport)
      if pageCountCache[cacheKey] != normalizedCount {
        pageCountCache[cacheKey] = normalizedCount
        measuredDisplayPageCounts[chapterIndex] = normalizedCount
        savePageCountCache()
      }
    }

    func reportDocumentLoadFailure(_ error: Error, chapterIndex: Int, rootURL: URL?) {
      guard !isLoading, let rootURL, rootURL == resourceRootURL else { return }
      logger.error("EPUB document load failed: chapter=\(chapterIndex), error=\(error)")
      markChapterLoadFailed(chapterIndex)
      errorMessage = offlineEpubRecoveryMessage()
    }

    func useWebViewForSession() {
      renderingEngineOverride = .webView
    }

    func clearRenderingEngineOverride() {
      renderingEngineOverride = nil
    }

    func markChapterLoadFailed(_ chapterIndex: Int) {
      chapterPageCounts[chapterIndex] = 1
      failedChapterIndexes.insert(chapterIndex)
      normalizeCurrentPosition(adjustPageCount: false)
      updateLocation(chapterIndex: currentChapterIndex, pageIndex: currentPageIndex)
    }

    #if os(macOS)
      var labelTopOffset: CGFloat { 8 }
      var labelBottomOffset: CGFloat { 8 }
    #endif
    /// Horizontal safe-area policy for full-bleed EPUB surfaces: iPhone
    /// containers avoid the landscape notch/Dynamic Island, while iPad lays
    /// out edge to edge. Vertical safe areas are already reserved by the
    /// reader chrome heights in `containerInsetsForLabels()`.
    var useSafeArea: Bool {
      #if os(iOS)
        return !PlatformHelper.isPad
      #else
        return true
      #endif
    }

    func containerInsetsForLabels() -> ReaderContainerInsets {
      #if os(iOS)
        // iOS floats constant-height reading/controls bars over a full-bleed
        // page surface so page curls span the entire screen; reserve the bar
        // heights plus breathing room so the text viewport matches the space
        // between the bars and never changes when controls toggle.
        return ReaderContainerInsets(
          top: chromeInsets.top + 8,
          left: 0,
          bottom: chromeInsets.bottom + 8,
          right: 0
        )
      #else
        return WebPubInfoOverlaySupport.containerInsets(
          topOffset: labelTopOffset,
          bottomOffset: labelBottomOffset
        )
      #endif
    }

    // MARK: - Chrome & Tap Zones

    func setControlsVisible(_ visible: Bool, animated: Bool = true) {
      guard showsControls != visible else { return }
      if animated {
        withAnimation(.appCurve(0.24)) {
          showsControls = visible
        }
      } else {
        showsControls = visible
      }
    }

    func toggleControls() {
      setControlsVisible(!showsControls)
    }

    /// Routes a page tap through the chrome gate. While controls are visible,
    /// any page tap only dismisses them; tap zones navigate only while reading.
    /// - Returns: `-1` or `1` for a page-turn step, or `nil` when consumed.
    func pageTurnStep(for action: TapZoneAction) -> Int? {
      if showsControls {
        setControlsVisible(false)
        return nil
      }
      switch action {
      case .previous:
        return -1
      case .next:
        return 1
      case .toggleControls:
        toggleControls()
        return nil
      }
    }

    #if os(iOS)
      /// Running header/footer drawn on the page surface so page curls and
      /// cover turns carry them with the page.
      func runningLabels(
        chapterIndex: Int,
        pageIndex: Int,
        pageCount: Int,
        isContent: Bool
      ) -> EpubRunningLabels {
        let tint = theme.uiColorText
        let topPadding = chromeLabelTopPadding
        let bottomPadding = chromeLabelBottomPadding
        let isRTL = publicationReadingProgression == .rtl
        guard isContent, readingOrder.indices.contains(chapterIndex) else {
          return .hidden(
            tintColor: tint, isRTL: isRTL, headerTopPadding: topPadding, footerBottomPadding: bottomPadding)
        }
        let count = max(1, pageCount)
        let clampedPage = max(0, min(pageIndex, count - 1))
        let chapterTitle = inheritedChapterTitle(at: chapterIndex)
        let chapterProgress = Double(clampedPage + 1) / Double(count)
        let totalProgress = totalProgression(
          chapterIndex: chapterIndex, pageIndex: clampedPage, chapterProgress: chapterProgress)
        let bookPages = bookPageProgress(chapterIndex: chapterIndex, pageIndex: clampedPage)
        let flow: WebPubInfoOverlaySupport.FlowStyle = flowStyle == .paged ? .paged : .scrolled
        let prefs = overlayPreferences

        func text(_ item: EpubOverlayTextItem) -> String? {
          guard
            let value = WebPubInfoOverlaySupport.text(
              for: item,
              flowStyle: flow,
              bookTitle: bookTitle,
              chapterTitle: chapterTitle,
              totalProgression: totalProgress,
              currentPageIndex: clampedPage,
              totalPagesInChapter: count,
              bookPage: bookPages?.currentPage,
              totalBookPages: bookPages?.totalPages
            )
          else { return nil }
          let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
          return trimmed.isEmpty ? nil : trimmed
        }

        return EpubRunningLabels(
          headerLeading: text(prefs.readerHeaderLeading),
          headerCenter: text(prefs.readerHeaderCenter),
          headerTrailing: text(prefs.readerHeaderTrailing),
          footerLeading: text(prefs.readerFooterLeading),
          footerCenter: text(prefs.readerFooterCenter),
          footerTrailing: text(prefs.readerFooterTrailing),
          progress: totalProgress,
          showsProgressBar: prefs.showsReaderProgressBar,
          tintColor: tint,
          isRTL: isRTL,
          headerTopPadding: topPadding,
          footerBottomPadding: bottomPadding
        )
      }
    #endif

    // MARK: - Navigation

    func commitInteractiveNavigation(
      _ action: ReaderNavigationAction, chapterIndex: Int, pageIndex: Int, layout: EpubPageLayout,
      destination: EpubNavigationDestination
    ) {
      if layout == .loading
        || (layout.isContent && destination.pageIndex(pageCount: layout.pageCount ?? 1) != pageIndex)
      {
        requestNavigation(chapterIndex: chapterIndex, destination: destination, origin: .navigation(action))
        return
      }
      committedSearchLocation = nil
      if navigationRequest != nil { navigationID = UUID() }
      navigationRequest = nil
      receiveLanding(
        EpubPageLanding(
          chapterIndex: chapterIndex, pageIndex: pageIndex, layout: layout, navigationID: navigationID,
          origin: .navigation(action)
        ))
    }

    func receiveLanding(_ landing: EpubPageLanding) {
      guard landing.navigationID == navigationID,
        readingOrder.indices.contains(landing.chapterIndex), let pageCount = landing.layout.pageCount
      else { return }
      let departure = navigationRequest?.departure ?? displayedPosition
      if landing.layout.isContent {
        updateChapterPageCount(pageCount, for: landing.chapterIndex, persists: landing.persistsPageCount)
      } else {
        markChapterLoadFailed(landing.chapterIndex)
      }
      if navigationRequest == nil,
        landing.chapterIndex != currentChapterIndex || landing.pageIndex != currentPageIndex
      {
        committedSearchLocation = nil
      }
      let request = navigationRequest
      let origin = request?.origin ?? landing.origin
      if let request {
        guard request.chapterIndex == landing.chapterIndex else { return }
        if landing.layout.isContent {
          switch request.destination {
          case .anchor(let anchor):
            guard landing.resolvedAnchor == anchor else { return }
            if case .text(let location) = anchor {
              if landing.anchorWasFound {
                committedSearchLocation = (landing.chapterIndex, location)
              } else {
                committedSearchLocation = nil
                ErrorManager.shared.alert(
                  error: AppErrorType.unknown(
                    message: String(localized: "This search result could not be located in the chapter.")))
              }
            }
          default:
            guard landing.pageIndex == request.destination.pageIndex(pageCount: pageCount) else { return }
          }
        }
        navigationRequest = nil
      }
      let pageIndex = max(0, min(landing.pageIndex, pageCount - 1))
      updatePresentation(landing, pageIndex: pageIndex)
      guard landing.layout.isContent, landing.anchorWasFound else { return }
      switch origin {
      case .layout:
        progressSession?.establishStart(displayedPosition)
      case .navigation(let action):
        guard departure != displayedPosition, beginNavigation(action, from: departure) else { return }
        recordPosition()
      case .remoteChoice:
        persistChosenPosition()
      }
    }

    private func updatePresentation(_ landing: EpubPageLanding, pageIndex: Int) {
      let moved = landing.chapterIndex != currentChapterIndex || pageIndex != currentPageIndex
      if moved {
        dismissFootnote()
        #if os(iOS)
          closeImageViewer()
        #endif
      } else {
        footnote = nil
      }
      currentChapterIndex = landing.chapterIndex
      currentPageIndex = pageIndex
      committedContentLocation =
        landing.layout.isContent
        ? pageLocation(chapterIndex: landing.chapterIndex, pageIndex: pageIndex) : nil
      if !isLastPage(chapterIndex: currentChapterIndex, pageIndex: pageIndex) { hasReachedEnd = false }
      updateLocation(chapterIndex: currentChapterIndex, pageIndex: pageIndex)
    }

    func restoreLastPage() {
      guard let position = lastPagePosition() else { return }
      requestNavigation(chapterIndex: position.chapterIndex, destination: .lastPage, origin: .layout)
    }

    func navigateToPage(chapterIndex: Int, pageIndex: Int, input: ReaderNavigationAction) {
      guard !readingOrder.isEmpty else { return }
      let chapter = max(0, min(chapterIndex, readingOrder.count - 1))
      requestNavigation(
        chapterIndex: chapter, destination: pageIndex < 0 ? .lastPage : .page(max(0, pageIndex)),
        origin: .navigation(input))
    }

    private func navigateToProgression(
      chapterIndex: Int, progression: Double, origin: EpubPositionOrigin
    ) {
      requestNavigation(
        chapterIndex: chapterIndex, destination: .fraction(min(max(progression, 0), 1)),
        origin: origin
      )
    }

    private func requestNavigation(
      chapterIndex: Int, destination: EpubNavigationDestination, origin: EpubPositionOrigin
    ) {
      guard readingOrder.indices.contains(chapterIndex) else { return }
      dismissFootnote()
      #if os(iOS)
        closeImageViewer()
      #endif
      committedSearchLocation = nil
      navigationID = UUID()
      navigationRequest = EpubNavigationRequest(
        id: navigationID, chapterIndex: chapterIndex, destination: destination,
        origin: origin, departure: displayedPosition
      )
    }

    private func normalizeCurrentPosition(adjustPageCount: Bool = true) {
      guard !readingOrder.isEmpty else {
        currentChapterIndex = 0
        currentPageIndex = 0
        return
      }
      let chapterIndex = max(0, min(currentChapterIndex, readingOrder.count - 1))
      let pageIndex = normalizedPageIndex(
        currentPageIndex,
        chapterIndex: chapterIndex,
        adjustPageCount: adjustPageCount
      )
      currentChapterIndex = chapterIndex
      currentPageIndex = pageIndex
    }

    private func normalizedPageIndex(
      _ pageIndex: Int,
      chapterIndex: Int,
      adjustPageCount: Bool
    ) -> Int {
      let safeIndex = max(0, pageIndex)
      let storedCount = chapterPageCounts[chapterIndex] ?? 1
      let effectiveCount = adjustPageCount ? max(storedCount, safeIndex + 1) : storedCount
      if adjustPageCount, effectiveCount != storedCount {
        chapterPageCounts[chapterIndex] = effectiveCount
      }
      return min(safeIndex, effectiveCount - 1)
    }

    private func pageOffsetBeforeChapter(_ chapterIndex: Int) -> Int {
      guard chapterIndex > 0 else { return 0 }
      var offset = 0
      for idx in 0..<chapterIndex {
        offset += max(1, chapterPageCounts[idx] ?? 1)
      }
      return offset
    }

    private func totalPageCount() -> Int {
      guard !readingOrder.isEmpty else { return 0 }
      var total = 0
      for idx in 0..<readingOrder.count {
        total += max(1, chapterPageCounts[idx] ?? 1)
      }
      return total
    }

    private func buildTOCTitleMap(from links: [WebPubLink]) -> [String: String] {
      var map: [String: String] = [:]
      func collect(_ links: [WebPubLink]) {
        for link in links {
          if let href = link.href, let title = link.title, !title.isEmpty {
            map[Self.normalizedHref(href)] = title
          }
          if let children = link.children {
            collect(children)
          }
        }
      }
      collect(links)
      return map
    }

    private func updateLocation(chapterIndex: Int, pageIndex: Int) {
      guard let location = pageLocation(chapterIndex: chapterIndex, pageIndex: pageIndex) else {
        currentLocation = nil
        return
      }
      let chapterProgress =
        location.pageCount > 0
        ? Double(location.pageIndex + 1) / Double(location.pageCount)
        : nil
      let total =
        hasFullTextWeights
        ? totalProgression(location: location, chapterProgress: chapterProgress)
        : nil
      currentLocation = WebPubLocation(
        href: location.href,
        title: location.title,
        progression: chapterProgress,
        totalProgression: total,
        pageIndex: location.pageIndex,
        pageCount: location.pageCount
      )
    }

    func totalProgression(
      location: WebPubPageLocation,
      chapterProgress: Double?
    ) -> Double? {
      totalProgression(
        chapterIndex: location.chapterIndex,
        pageIndex: location.pageIndex,
        chapterProgress: chapterProgress
      )
    }

    func totalProgression(
      chapterIndex: Int,
      pageIndex: Int,
      chapterProgress: Double?
    ) -> Double? {
      if hasFullTextWeights,
        let chapterWeight = chapterTextWeights[chapterIndex],
        totalTextWeight > 0,
        let chapterProgress
      {
        var beforeWeight = 0
        if chapterIndex > 0 {
          for idx in 0..<chapterIndex {
            beforeWeight += chapterTextWeights[idx] ?? 0
          }
        }
        let progressed = Double(beforeWeight) + (chapterProgress * Double(chapterWeight))
        return progressed / Double(totalTextWeight)
      }

      let totalPages = totalPageCount()
      guard totalPages > 0 else { return nil }
      let pageOffset = pageOffsetBeforeChapter(chapterIndex)
      let overallIndex = pageOffset + pageIndex
      return Double(overallIndex + 1) / Double(totalPages)
    }

    var totalSeekFraction: Double? {
      guard pageLocation(chapterIndex: currentChapterIndex, pageIndex: currentPageIndex) != nil else {
        return nil
      }
      return seekFraction(chapterIndex: currentChapterIndex, pageIndex: currentPageIndex)
    }

    /// Book-wide page position for reader chrome. Measured chapters use their
    /// exact layout counts; unmeasured chapters are estimated from text weight
    /// so the total reflects the whole book before every chapter is paginated.
    var bookPageProgress: EpubBookPageProgress? {
      bookPageProgress(chapterIndex: currentChapterIndex, pageIndex: currentPageIndex)
    }

    func bookPageProgress(chapterIndex: Int, pageIndex: Int) -> EpubBookPageProgress? {
      guard !readingOrder.isEmpty, readingOrder.indices.contains(chapterIndex) else { return nil }
      let counts = displayPageCounts()
      let total = counts.reduce(0, +)
      guard total > 0 else { return nil }
      let offset = counts[..<chapterIndex].reduce(0, +)
      let localPage = min(max(0, pageIndex), counts[chapterIndex] - 1)
      return EpubBookPageProgress(currentPage: offset + localPage + 1, totalPages: total)
    }

    /// Seek fraction of the position `returnToPreviousPosition()` jumps back to,
    /// marked on the progress bar while a return is available.
    var returnSeekFraction: Double? {
      guard let origin = positionBackStack.last else { return nil }
      return seekFraction(chapterIndex: origin.chapterIndex, pageIndex: origin.pageIndex)
    }

    private static let maxScrubTickCount = 24

    /// Chapter start fractions along the seek bar, used for scrub tick marks.
    /// Ticks follow TOC chapters rather than raw spine items so split chapter
    /// files do not turn the bar into a dense comb; very large chapter counts
    /// fall back to top-level TOC sections.
    /// Resolved once per book load so rendering the scrubber never walks the
    /// TOC tree or normalizes hrefs on every drag frame.
    private var scrubBoundaryChapterIndexes: [Int] = []

    var chapterBoundaryFractions: [Double] {
      let weights: [Int]
      if hasFullTextWeights, totalTextWeight > 0 {
        let textWeights = chapterTextWeights
        weights = readingOrder.indices.map { textWeights[$0] ?? 0 }
      } else {
        let pageCounts = chapterPageCounts
        weights = readingOrder.indices.map { max(1, pageCounts[$0] ?? 1) }
      }
      let total = weights.reduce(0, +)
      guard total > 0 else { return [] }
      let boundaries = Set(scrubBoundaryChapterIndexes)
      var offset = 0
      var fractions: [Double] = []
      for (index, weight) in weights.enumerated() {
        if boundaries.contains(index), offset > 0, offset < total {
          fractions.append(Double(offset) / Double(total))
        }
        offset += weight
      }
      return fractions
    }

    private func resolveScrubBoundaryChapterIndexes() -> [Int] {
      guard readingOrder.count > 1 else { return [] }
      let leafIndexes = tocChapterIndexes(from: Self.leafTOCLinks(tableOfContents))
      if leafIndexes.count > Self.maxScrubTickCount {
        let topIndexes = tocChapterIndexes(from: tableOfContents)
        return topIndexes.count > 1 ? topIndexes : leafIndexes
      }
      return leafIndexes.isEmpty ? Array(readingOrder.indices) : leafIndexes
    }

    private func tocChapterIndexes(from links: [WebPubLink]) -> [Int] {
      var seen = Set<Int>()
      var indexes: [Int] = []
      for link in links {
        guard let href = link.href, let index = chapterIndexForHref(href), seen.insert(index).inserted else {
          continue
        }
        indexes.append(index)
      }
      return indexes.sorted()
    }

    private static func leafTOCLinks(_ links: [WebPubLink]) -> [WebPubLink] {
      var leaves: [WebPubLink] = []
      for link in links {
        if let children = link.children, !children.isEmpty {
          leaves.append(contentsOf: leafTOCLinks(children))
        } else {
          leaves.append(link)
        }
      }
      return leaves
    }

    func scrubPreview(forTotalFraction fraction: Double) -> EpubScrubPreview? {
      let target = min(max(fraction, 0), 1)
      guard let resolved = resolveSeekTarget(forTotalFraction: target) else { return nil }
      return EpubScrubPreview(
        fraction: target,
        chapterIndex: resolved.chapterIndex,
        pageIndex: resolved.pageIndex,
        chapterTitle: chapterDisplayTitle(at: resolved.chapterIndex),
        bookPage: resolved.bookPage,
        totalPages: resolved.totalPages
      )
    }

    /// Spine items split out of one chapter often have no TOC entry of their own;
    /// inherit the nearest preceding chapter title so chrome, bookmarks, and
    /// previews name the chapter the reader recognizes from the table of contents.
    private func inheritedChapterTitle(at index: Int) -> String? {
      guard readingOrder.indices.contains(index) else { return nil }
      for candidate in stride(from: index, through: 0, by: -1) {
        let link = readingOrder[candidate]
        let raw = link.title ?? tocTitleByHref[Self.normalizedHref(link.href ?? "")]
        if let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty {
          return trimmed
        }
      }
      return nil
    }

    private func chapterDisplayTitle(at index: Int) -> String {
      inheritedChapterTitle(at: index) ?? String(localized: "Chapter \(index + 1)")
    }

    /// Seeks to a fraction in the same mapping as `totalSeekFraction`, recording
    /// the origin so the reader can jump back. Scrubbing within the current
    /// page's own fraction band is a no-op. Returns whether a jump was requested.
    @discardableResult
    func seek(toTotalFraction fraction: Double) -> Bool {
      let target = min(max(fraction, 0), 1)
      guard let resolved = resolveSeekTarget(forTotalFraction: target) else { return false }

      if resolved.chapterIndex == currentChapterIndex,
        let lower = seekFraction(chapterIndex: currentChapterIndex, pageIndex: currentPageIndex),
        let upper = seekFraction(chapterIndex: currentChapterIndex, pageIndex: currentPageIndex + 1)
      {
        let epsilon = 1e-9
        if target >= lower - epsilon, target <= upper + epsilon {
          return false
        }
      }

      recordCurrentPositionForReturn()
      if knownPageCount(at: resolved.chapterIndex) != nil {
        navigateToPage(
          chapterIndex: resolved.chapterIndex, pageIndex: resolved.pageIndex, input: ReaderNavigationAction())
      } else {
        navigateToProgression(
          chapterIndex: resolved.chapterIndex, progression: resolved.chapterFraction, origin: .input)
      }
      return true
    }

    /// Steps the seek position by whole pages along the seek scale, recording
    /// the origin just like a scrub jump. Used by accessibility adjustments.
    func stepSeekPosition(pageOffset: Int) {
      guard pageOffset != 0, totalSeekFraction != nil else { return }
      let epsilon = 1e-6
      if pageOffset > 0,
        let upper = seekFraction(chapterIndex: currentChapterIndex, pageIndex: currentPageIndex + 1)
      {
        seek(toTotalFraction: min(1, upper + epsilon))
      } else if pageOffset < 0,
        let lower = seekFraction(chapterIndex: currentChapterIndex, pageIndex: currentPageIndex)
      {
        seek(toTotalFraction: max(0, lower - epsilon))
      }
    }

    /// Maps a chapter page index to the global seek scale. `pageIndex` may equal
    /// the chapter's page count to address the chapter's upper boundary.
    private func seekFraction(chapterIndex: Int, pageIndex: Int) -> Double? {
      guard readingOrder.indices.contains(chapterIndex) else { return nil }
      let count = max(1, chapterPageCounts[chapterIndex] ?? 1)
      let page = Double(max(0, pageIndex))
      if hasFullTextWeights, totalTextWeight > 0 {
        var beforeWeight = 0
        if chapterIndex > 0 {
          for idx in 0..<chapterIndex {
            beforeWeight += chapterTextWeights[idx] ?? 0
          }
        }
        let chapterWeight = Double(chapterTextWeights[chapterIndex] ?? 0)
        let progressed = Double(beforeWeight) + (page / Double(count)) * chapterWeight
        return min(max(progressed / Double(totalTextWeight), 0), 1)
      }
      let total = totalPageCount()
      guard total > 0 else { return nil }
      let offset = pageOffsetBeforeChapter(chapterIndex)
      return min(max((Double(offset) + page) / Double(total), 0), 1)
    }

    private func resolveSeekTarget(
      forTotalFraction fraction: Double
    ) -> (
      chapterIndex: Int, pageIndex: Int, chapterFraction: Double, bookPage: Int, totalPages: Int
    )? {
      guard !readingOrder.isEmpty else { return nil }
      let counts = displayPageCounts()
      let totalPages = max(1, counts.reduce(0, +))
      var chapterIndex = readingOrder.count - 1
      var chapterFraction = 1.0

      if hasFullTextWeights, totalTextWeight > 0 {
        let targetWeight = fraction * Double(totalTextWeight)
        var accumulated = 0.0
        for idx in readingOrder.indices {
          let weight = Double(chapterTextWeights[idx] ?? 0)
          if accumulated + weight > targetWeight || idx == readingOrder.count - 1 {
            chapterIndex = idx
            chapterFraction = weight > 0 ? min(max((targetWeight - accumulated) / weight, 0), 1) : 0
            break
          }
          accumulated += weight
        }
      } else {
        let measuredTotal = totalPageCount()
        guard measuredTotal > 0 else { return nil }
        let overallIndex = min(measuredTotal - 1, max(0, Int((fraction * Double(measuredTotal)).rounded(.down))))
        var offset = 0
        for idx in readingOrder.indices {
          let count = max(1, chapterPageCounts[idx] ?? 1)
          if overallIndex < offset + count || idx == readingOrder.count - 1 {
            chapterIndex = idx
            let localIndex = min(count - 1, max(0, overallIndex - offset))
            chapterFraction = count > 1 ? Double(localIndex) / Double(count) : 0
            break
          }
          offset += count
        }
      }

      let displayCount = counts[chapterIndex]
      let pageIndex = min(displayCount - 1, max(0, Int((chapterFraction * Double(displayCount)).rounded(.down))))
      let bookOffset = counts[..<chapterIndex].reduce(0, +)
      return (chapterIndex, pageIndex, chapterFraction, bookOffset + pageIndex + 1, totalPages)
    }

    private func knownPageCount(at index: Int) -> Int? {
      measuredDisplayPageCounts[index]
    }

    /// Exact counts where the current geometry has been measured, else a
    /// text-weight estimate scaled by the measured chapters' density.
    private func displayPageCounts() -> [Int] {
      var measuredPages = 0
      var measuredWeight = 0
      for index in readingOrder.indices {
        if let count = knownPageCount(at: index), let weight = chapterTextWeights[index] {
          measuredPages += max(1, count)
          measuredWeight += weight
        }
      }
      let pagesPerCharacter = measuredWeight > 0 ? Double(measuredPages) / Double(measuredWeight) : 0
      return readingOrder.indices.map { index in
        if let count = knownPageCount(at: index) { return max(1, count) }
        if pagesPerCharacter > 0, let weight = chapterTextWeights[index] {
          return max(1, Int((Double(weight) * pagesPerCharacter).rounded()))
        }
        return max(1, chapterPageCounts[index] ?? 1)
      }
    }

    private func updateProgression(chapterIndex: Int, pageIndex: Int) {
      guard navigationRequest == nil, AppConfig.current.instanceId == instanceId else {
        logger.warning(
          "⏭️ [Progress/Epub] Capture skipped: navigation or server changed, book=\(bookId)"
        )
        return
      }
      guard let location = pageLocation(chapterIndex: chapterIndex, pageIndex: pageIndex) else { return }
      let pageChapterProgress =
        location.pageCount > 0
        ? (Double(location.pageIndex) + 0.5) / Double(location.pageCount)
        : nil
      // Page-start fraction in both the weighted and fallback paths, so the saved
      // page derived from it is this page and only `hasReachedEnd` completes the book.
      let pageTotalProgress = seekFraction(chapterIndex: chapterIndex, pageIndex: pageIndex) ?? 0
      let chapterProgress = hasReachedEnd ? 1 : pageChapterProgress
      let totalProgressionValue = hasReachedEnd ? 1 : pageTotalProgress

      let totalProgression = Float(min(max(totalProgressionValue, 0), 1))
      let chapterProgression: Float? = chapterProgress.map { Float(min(max($0, 0), 1)) }

      let r2Location = R2Locator.Location(
        fragments: nil,
        progression: chapterProgression,
        position: nil,
        totalProgression: totalProgression
      )

      let locator = R2Locator(
        href: stripResourcePrefix(location.href),
        type: location.type ?? "text/html",
        title: location.title,
        locations: r2Location,
        text: nil,
        koboSpan: nil
      )

      let progression = R2Progression(
        modified: Date(),
        device: R2Device(
          id: AppConfig.deviceIdentifier,
          name: AppConfig.userAgent
        ),
        locator: locator
      )

      let activeBookId = bookId
      let logger = self.logger

      logger.debug(
        "📝 [Progress/Epub] Prepared payload: book=\(activeBookId), href=\(locator.href), progression=\(locator.locations?.progression ?? 0), totalProgression=\(locator.locations?.totalProgression ?? 0), globalPage=\(pageOffsetBeforeChapter(chapterIndex) + pageIndex + 1), offline=\(AppConfig.isOffline)"
      )
      let pageOffset = pageOffsetBeforeChapter(chapterIndex)
      let globalPageNumber = pageOffset + pageIndex + 1

      logger.debug(
        "📮 [Progress/Epub] Submit to dispatch service: book=\(activeBookId), href=\(locator.href), globalPage=\(globalPageNumber)"
      )

      let capturedInstanceId = instanceId
      let persistenceMode: ProgressPersistenceMode =
        capturedInstanceId == LocalInstance.instanceId
        ? .localOnly
        : (resumeSyncState.allowsUpload ? .synced : .deferred)
      progressSession?.enqueue { source in
        await ReaderProgressDispatchService.shared.submitEpubProgression(
          source: source,
          globalPageNumber: globalPageNumber, progression: progression,
          mode: persistenceMode)
      }
    }

    private func refreshChapterPageCounts(keepingCurrent: Bool) {
      guard !readingOrder.isEmpty else { return }

      var effectiveViewport = viewportSize
      if effectiveViewport.width <= 0 {
        effectiveViewport = Self.defaultViewportSize
      }

      measuredDisplayPageCounts = [:]
      for (index, link) in readingOrder.enumerated() {
        let cacheKey = pageCountCacheKey(for: link.href ?? "", viewport: effectiveViewport)
        let cachedCount = pageCountCache[cacheKey].map { max(1, $0) }
        measuredDisplayPageCounts[index] = cachedCount
        // The current page number belongs to the layout on screen, so its chapter
        // keeps that layout's count until the new one lands.
        if let cachedCount, !keepingCurrent || index != currentChapterIndex {
          chapterPageCounts[index] = cachedCount
        } else if keepingCurrent, let existing = chapterPageCounts[index] {
          // Keep the last measured count until the new geometry reports, so
          // uncached resizes (rotation, chrome insets) do not flash 1 page left.
          chapterPageCounts[index] = max(1, existing)
        } else {
          chapterPageCounts[index] = 1
        }
      }
      if keepingCurrent {
        normalizeCurrentPosition()
      }
      updateLocation(chapterIndex: currentChapterIndex, pageIndex: currentPageIndex)
    }

    private func refreshChapterTextWeights() {
      chapterTextWeights = [:]
      for (index, link) in readingOrder.enumerated() {
        let key = Self.normalizedHref(link.href ?? "")
        if let cached = textLengthCache[key] {
          chapterTextWeights[index] = max(1, cached)
        }
      }
      recomputeTextWeightState()
      computeMissingTextWeights()
    }

    private func recomputeTextWeightState() {
      totalTextWeight = chapterTextWeights.values.reduce(0, +)
      hasFullTextWeights = chapterTextWeights.count == readingOrder.count && totalTextWeight > 0
    }

    private func computeMissingTextWeights() {
      guard !readingOrder.isEmpty, let root = resourceRootURL else { return }
      textLengthTask?.cancel()

      let readingOrder = self.readingOrder
      let cachedLengths = textLengthCache
      let activeBookId = bookId
      let activeInstanceId = instanceId
      textLengthTask = Task.detached(priority: .utility) { [weak self] in
        var lengths = cachedLengths
        var pending: [Int: Int] = [:]
        let clock = ContinuousClock()
        var lastPublication: ContinuousClock.Instant?
        for (index, link) in readingOrder.enumerated() {
          if Task.isCancelled { return }
          let key = Self.normalizedHref(link.href ?? "")
          if cachedLengths[key] != nil { continue }
          if let length = lengths[key] {
            pending[index] = length
          } else {
            guard let href = link.href else { continue }
            let url = BookStorageLayout.resolvedWebPubResourceURL(root: root, href: href)
            guard let data = try? Data(contentsOf: url) else { continue }
            let length = max(1, ReaderXHTMLParser.textLength(from: data, baseURL: url) ?? 0)
            lengths[key] = length
            pending[index] = length
          }
          if lastPublication.map({ clock.now - $0 >= .milliseconds(100) }) ?? true {
            await self?.applyTextWeights(pending, lengths: lengths, bookId: activeBookId, instanceId: activeInstanceId)
            pending.removeAll(keepingCapacity: true)
            lastPublication = clock.now
          }
        }
        guard !Task.isCancelled else { return }
        await self?.applyTextWeights(pending, lengths: lengths, bookId: activeBookId, instanceId: activeInstanceId)
        guard !Task.isCancelled, lengths != cachedLengths else { return }
        let cacheURL = root.appendingPathComponent("text-length.json", isDirectory: false)
        if let data = try? JSONEncoder().encode(lengths) {
          try? data.write(to: cacheURL, options: [.atomic])
        }
      }
    }

    private func applyTextWeights(_ weights: [Int: Int], lengths: [String: Int], bookId: String, instanceId: String) {
      guard !Task.isCancelled, self.bookId == bookId, self.instanceId == instanceId, !weights.isEmpty else { return }
      textLengthCache = lengths
      chapterTextWeights.merge(weights) { _, new in new }
      recomputeTextWeightState()
      updateLocation(chapterIndex: currentChapterIndex, pageIndex: currentPageIndex)
    }

    private func cacheChapterURLs() {
      guard let root = resourceRootURL else { return }
      chapterURLCache = Dictionary(
        uniqueKeysWithValues: readingOrder.enumerated().compactMap { index, link in
          guard let href = link.href else { return nil }
          return (index, BookStorageLayout.webPubResourceURL(root: root, href: href))
        })
    }

    private func offlineEpubRecoveryMessage() -> String {
      "Offline EPUB files are incomplete. Please delete and re-download this book."
    }

    private func loadTextLengthCache() {
      guard let rootURL = resourceRootURL else { return }
      let cacheURL = rootURL.appendingPathComponent("text-length.json", isDirectory: false)
      guard let data = try? Data(contentsOf: cacheURL) else { return }
      if let decoded = try? JSONDecoder().decode([String: Int].self, from: data) {
        textLengthCache = decoded
      }
    }

    private func loadPageCountCache() {
      guard let rootURL = resourceRootURL else { return }
      let cacheURL = rootURL.appendingPathComponent("page-counts.json", isDirectory: false)
      guard let data = try? Data(contentsOf: cacheURL) else { return }
      if let decoded = try? JSONDecoder().decode([String: Int].self, from: data) {
        pageCountCache = decoded
      }
    }

    private func savePageCountCache() {
      guard let rootURL = resourceRootURL else { return }
      let cacheURL = rootURL.appendingPathComponent("page-counts.json", isDirectory: false)
      let encoder = JSONEncoder()
      encoder.outputFormatting = [.sortedKeys]
      if let data = try? encoder.encode(pageCountCache) {
        try? data.write(to: cacheURL, options: [.atomic])
      }
    }

    private func pageCountCacheKey(for href: String, viewport: CGSize) -> String {
      "\(href)|\(Int(viewport.width))x\(Int(viewport.height))|\(preferencesCacheKey)"
    }

    private func chapterIndexForHref(_ href: String) -> Int? {
      let normalized = Self.normalizedHref(href)
      return chapterIndexByHref[normalized]
    }

    private func remoteProgression(for opening: ReaderOpeningPosition) async -> EpubProgressionSyncResult {
      let source = opening.source
      let session = InstanceSession.current
      func isCurrent() -> Bool {
        !Task.isCancelled && session.instanceId == source.instanceId && session.isActive
          && progressSource === source && source.isOpen
      }
      guard isCurrent() else { return .superseded }
      await ProgressSyncService.shared.syncPendingProgress(instanceId: source.instanceId, showsNotifications: false)
      do {
        let snapshot = try await ProgressSyncService.shared.catalogSnapshot(session: session)
        guard isCurrent() else { return .superseded }
        let remoteState = await BookService.fetchRemoteWebPubProgression(bookId: source.bookId, session: session)
        guard isCurrent() else { return .superseded }
        let progression: R2Progression
        let fallback: ReadProgress?
        switch remoteState {
        case .available(let remote):
          progression = remote
          fallback = nil
        case .missing:
          guard let progress = opening.progress, !progress.completed, progress.page > 1 else { return .missing }
          fallback = progress
          guard
            let mapped = await restoreProgressionFromServerPage(
              bookId: source.bookId, instanceId: source.instanceId, progress: progress)
          else { return .failed }
          progression = mapped
        case .retryableFailure, .invalidPayload:
          return .failed
        }

        // A locator comes directly from the server. A mapped page also depends
        // on the opening progress still matching the catalog.
        guard isCurrent() else { return .superseded }
        do {
          let applied = try await DatabaseOperator.database().applyEpubProgression(
            bookId: source.bookId, progression: progression, from: snapshot, origin: .reader(source, fallback: fallback)
          )
          if fallback != nil && !applied { return .missing }
        } catch is CatalogSnapshot.Invalidated {
          if fallback != nil { return .missing }
          logger.debug("Skipped stale EPUB catalog write for \(source.bookId)")
        } catch {
          if fallback != nil { return .failed }
          logger.error("Failed to cache EPUB progression: \(error)")
        }
        guard isCurrent() else { return .superseded }
        return .available(progression)
      } catch {
        return isCurrent() ? .failed : .superseded
      }
    }

    private func canRestore(_ progression: R2Progression) -> Bool {
      guard chapterIndexForHref(progression.locator.href) != nil,
        let fraction = progression.locator.locations?.progression
      else { return false }
      return fraction.isFinite && (0...1).contains(fraction)
    }

    private func sameResumePosition(_ lhs: R2Progression, _ rhs: R2Progression?) -> Bool {
      guard let rhs,
        Self.normalizedHref(lhs.locator.href) == Self.normalizedHref(rhs.locator.href),
        let left = lhs.locator.locations?.progression, let right = rhs.locator.locations?.progression
      else { return false }
      return abs(left - right) < 0.000_001
    }

    /// One remote check per open. A newer remote position is offered; any
    /// other outcome, including failure, resumes uploads exactly like an
    /// offline open.
    private func checkRemoteProgression(_ opening: ReaderOpeningPosition) {
      let source = opening.source
      progressionCheckTask?.cancel()
      progressionCheckTask = Task { [weak self] in
        guard let self else { return }
        let result = await self.remoteProgression(for: opening)
        guard !Task.isCancelled, progressSource === source, source.isOpen,
          AppConfig.current.instanceId == source.instanceId
        else { return }
        switch result {
        case .superseded: return
        case .available(let progression)
        where canRestore(progression)
          && progression.modified > (resumeBaseline?.modified ?? .distantPast)
          && !sameResumePosition(progression, resumeBaseline):
          resumeSyncState = .offered(progression)
          return
        case .failed:
          notifyRemoteProgressionCheckFailed()
        case .available, .missing:
          break
        }
        resumeSyncState = .ready
        let persistenceTask = progressSession?.pendingSave
        await persistenceTask?.value
        await ReaderProgressDispatchService.shared.resumeEpubSynchronization(source: source)
      }
    }

    /// Automatic offline mode already announces the outage with its own toast.
    private func notifyRemoteProgressionCheckFailed() {
      guard !AppConfig.isOffline else { return }
      ErrorManager.shared.notify(message: String(localized: "Couldn't check server progress"))
    }

    func ignoreRemoteProgression() {
      progressionCheckTask?.cancel()
      progressionCheckTask = nil
      resumeSyncState = .ready
      persistChosenPosition()
    }

    func acceptRemoteProgression() {
      guard progressSource?.isOpen == true, let progression = resumeSyncState.offeredProgression,
        let chapter = chapterIndexForHref(progression.locator.href), canRestore(progression)
      else { return }
      resumeBaseline = progression
      resumeSyncState = .ready
      navigateToProgression(
        chapterIndex: chapter,
        progression: Double(progression.locator.locations?.progression ?? 0), origin: .remoteChoice)
    }

    private func persistChosenPosition() {
      guard navigationRequest == nil, committedContentLocation != nil else { return }
      progressSession?.choose(displayedPosition)
      recordPosition()
    }

    /// Maps a page-based server read progress to a locator using the WebPub
    /// positions endpoint. Returns nil when the page cannot be mapped, in which
    /// case the caller must treat the position as unknown rather than falling
    /// back to the first page.
    private func restoreProgressionFromServerPage(
      bookId: String,
      instanceId: String,
      progress: ReadProgress
    ) async -> R2Progression? {
      let page = progress.page
      guard
        let progression = await EpubPageProgressionMapper.shared.progression(
          bookId: bookId,
          page: page
        )
      else {
        return nil
      }

      guard chapterIndexForHref(progression.locator.href) != nil else {
        logger.warning(
          "⚠️ [Progress/Epub] Position locator does not match any chapter: book=\(bookId), href=\(progression.locator.href)"
        )
        return nil
      }

      guard !Task.isCancelled, self.bookId == bookId, AppConfig.current.instanceId == instanceId,
        canRestore(progression)
      else { return nil }
      let mapped = R2Progression(
        modified: progress.lastModified,
        device: progression.device, locator: progression.locator)
      logger.info(
        "📖 [Progress/Epub] Resumed from page-based server progress: book=\(bookId), page=\(page), href=\(progression.locator.href)"
      )
      return mapped
    }

    private func stripResourcePrefix(_ href: String) -> String {
      if let range = href.range(of: "/resource/", options: .backwards) {
        return String(href[range.upperBound...])
      }
      return href
    }

    nonisolated private static func normalizedHref(_ href: String) -> String {
      var trimmed = href.trimmingCharacters(in: .whitespacesAndNewlines)

      // Handle full Komga resource URLs
      if let range = trimmed.range(of: "/resource/", options: .backwards) {
        trimmed = String(trimmed[range.upperBound...])
      }

      if let components = URLComponents(string: trimmed), !components.path.isEmpty {
        return components.path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
      }
      return trimmed.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
    }

    private static var defaultViewportSize: CGSize {
      #if os(iOS)
        return UIScreen.main.bounds.size
      #elseif os(macOS)
        if let screen = NSScreen.main {
          return screen.frame.size
        }
        return CGSize(width: 1280, height: 800)
      #else
        return CGSize(width: 1280, height: 800)
      #endif
    }
  }

#endif
