//
// ReaderPresentationManager.swift
//
//

import Foundation
import Observation

#if os(iOS)
  import UIKit
#endif

@MainActor
@Observable
final class ReaderPresentationManager {
  private(set) var currentSession: ReaderSession?
  /// The session the reader surface renders. Closing clears `currentSession`
  /// (which drives presentation), but the displayed copy is retained until
  /// the dismiss animation finishes so the book — not a placeholder — is
  /// what animates away.
  private(set) var displayedSession: ReaderSession?
  private let logger = AppLogger(.reader)
  @ObservationIgnored private var progressOwner: (any ReaderProgressOwner)?

  #if os(iOS)
    private var backgroundFlushTaskID: UIBackgroundTaskIdentifier = .invalid
    private var backgroundFlushAwaitTask: Task<Void, Never>?
  #endif

  var handoffTitle: String {
    currentSession?.handoffTitle ?? ""
  }

  var handoffURL: URL? {
    currentSession?.handoffURL
  }

  var sourceBookId: String? {
    displayedSession?.sourceBookId
  }

  private(set) var readerCommandState = ReaderCommandState()
  private var readerCommandHandlers: ReaderCommandHandlers?

  #if os(macOS)
    private var openWindowHandler: (() -> Void)?
    private var isReaderWindowVisible = false
  #endif

  func present(
    book: Book,
    incognito: Bool,
    readListContext: ReaderReadListContext? = nil
  ) {
    #if os(macOS)
      if let currentSession {
        finishSession(
          currentSession,
          syncVisited: true,
          postsContentProjectionChange: true,
          endsReaderActivity: false
        )
        clearReaderCommands()
      }
    #else
      if currentSession != nil {
        closeReader(
          syncVisited: false,
          postsContentProjectionChange: false,
          endsReaderActivity: false
        )
      }
    #endif

    // An explicit read list (opened from that read list) always wins. Otherwise a
    // book of a read list the user is reading continues in that read list's
    // order, whatever the entry point — the way a series continues from anywhere.
    let resolvedReadListContext =
      readListContext ?? ReadListReadingService.shared.ownerContext(forBookId: book.id)
    let session = ReaderSession(
      book: book,
      incognito: incognito,
      readListContext: resolvedReadListContext
    )
    currentSession = session
    displayedSession = session

    #if os(macOS)
      guard let openWindowHandler else {
        logger.error("Reader window opener not configured")
        currentSession = nil
        displayedSession = nil
        return
      }
    #endif

    ContentProjectionNotifier.readerDidOpen(sessionID: session.id)
    DashboardRefreshCoordinator.shared.readerDidOpen(sessionID: session.id)
    recordReadListEntryPoint(session: session, bookId: book.id)

    #if os(iOS)
      ReaderLiveActivityManager.shared.readerDidOpen(book: book, incognito: incognito, instanceId: session.instanceId)
    #endif

    #if os(macOS)
      if !isReaderWindowVisible {
        openWindowHandler()
      }
    #endif
  }

  func registerProgressOwner(_ owner: any ReaderProgressOwner, for sessionID: UUID) -> Bool {
    guard currentSession?.id == sessionID else { return false }
    if progressOwner !== owner {
      progressOwner?.closeProgress()
      progressOwner = owner
    }
    return true
  }

  #if os(iOS)
    /// Flush in-flight read progress when the app backgrounds, requesting iOS background
    /// time so the URLSession PATCH can finish before the process is suspended. Without
    /// this, in-flight progress writes can be cancelled by iOS suspension and the user
    /// loses the trailing pages of their reading session.
    func flushForBackgrounding() {
      guard let session = currentSession else { return }
      guard !session.incognito else { return }
      guard let progressOwner else { return }

      // Drain any previous in-flight background flush before starting a fresh one.
      // Without this, a rapid background → foreground → switch-book → background
      // sequence within the 20s checkpoint window of the previous flush would skip
      // flushing the new session entirely (the old `backgroundFlushTaskID` is still
      // valid until its awaiter resolves), risking lost trailing pages on the new
      // session's suspension. iOS keeps the app alive while any UIBackgroundTask is
      // active, so ending the previous one and starting a fresh one is safe — the
      // newly-requested task carries the new session through suspension.
      endBackgroundFlushTask()

      backgroundFlushTaskID = UIApplication.shared.beginBackgroundTask(
        withName: "ReaderProgressFlush"
      ) { [weak self] in
        // iOS expiration handler: end the task immediately to avoid termination.
        // Any in-flight URLSession beyond this point is on its own; we cannot block.
        self?.endBackgroundFlushTask()
      }

      // Submit the flush regardless of whether iOS granted background time. In the
      // worst case (no time granted) the PATCH still has whatever foreground time
      // remains; that's strictly better than not flushing at all.
      let persistenceTask = progressOwner.flushProgress()

      // If no background time was granted, there is nothing more we can do — the
      // PATCH is best-effort under the remaining foreground window.
      guard backgroundFlushTaskID != .invalid else { return }

      logger.debug("📦 [Progress/Backgrounding] Started background flush task")

      // Await the dispatcher's checkpoint so the URLSession PATCH actually settles
      // before we release the iOS background time. Bounded by 20s to leave headroom
      // under the typical ~30s iOS background window.
      let bookIds = session.visitedBookIds.union([session.book.id])
      backgroundFlushAwaitTask = Task { [weak self] in
        await persistenceTask?.value
        guard !Task.isCancelled else { return }
        let checkpoint = await ReaderProgressDispatchService.shared.captureProgressCheckpoint(
          bookIds: bookIds,
          waitForRecentFlush: true
        )
        let settled = await ReaderProgressDispatchService.shared.waitUntilCheckpointReached(
          checkpoint,
          timeout: .seconds(20)
        )
        await MainActor.run {
          self?.logger.debug(
            "📦 [Progress/Backgrounding] Background flush \(settled ? "settled" : "timed out"); ending task"
          )
          self?.endBackgroundFlushTask()
        }
      }
    }

    private func endBackgroundFlushTask() {
      backgroundFlushAwaitTask?.cancel()
      backgroundFlushAwaitTask = nil
      guard backgroundFlushTaskID != .invalid else { return }
      UIApplication.shared.endBackgroundTask(backgroundFlushTaskID)
      backgroundFlushTaskID = .invalid
    }
  #endif

  func trackVisitedBook(sessionID: UUID, bookId: String, seriesId: String?) {
    guard var session = currentSession, session.id == sessionID else { return }
    session.visitedBookIds.insert(bookId)
    if let seriesId {
      session.visitedSeriesIds.insert(seriesId)
    }
    currentSession = session
    displayedSession = session
  }

  func updateHandoff(sessionID: UUID, title: String, url: URL?) {
    guard var session = currentSession, session.id == sessionID else { return }
    session.handoffTitle = title
    session.handoffURL = url
    currentSession = session
    displayedSession = session
  }

  func updatePresentedBook(sessionID: UUID, book: Book) {
    guard var session = currentSession, session.id == sessionID else { return }
    let movedToAnotherBook = session.book.id != book.id
    session.book = book
    currentSession = session
    displayedSession = session
    // Seamless cross-book continuation moves the presented book inside one
    // session; keep the read list's position on the book actually being read.
    if movedToAnotherBook {
      recordReadListEntryPoint(session: session, bookId: book.id)
    }
    #if os(iOS)
      ReaderLiveActivityManager.shared.readerDidUpdateBook(book, incognito: session.incognito)
    #endif
  }

  /// Records the read list this session reads through, so the dashboard and
  /// later sessions keep continuing in that read list's order.
  private func recordReadListEntryPoint(session: ReaderSession, bookId: String) {
    guard !session.incognito, let readListId = session.readListContext?.id, !bookId.isEmpty else { return }
    ReadListReadingService.shared.recordReading(
      readListId: readListId,
      bookId: bookId,
      instanceId: session.instanceId
    )
  }

  func closeReader(
    syncVisited: Bool = true,
    postsContentProjectionChange: Bool = true,
    endsReaderActivity: Bool = true
  ) {
    guard let currentSession else { return }

    finishSession(
      currentSession,
      syncVisited: syncVisited,
      postsContentProjectionChange: postsContentProjectionChange,
      endsReaderActivity: endsReaderActivity
    )

    #if os(iOS)
      ReaderLiveActivityManager.shared.readerDidClose()
    #endif

    #if os(macOS)
      clearReaderCommands()
    #endif

    self.currentSession = nil
  }

  /// Called when the reader cover's dismiss animation has finished; only
  /// then is the retained displayed session released. A session presented
  /// during the animation keeps its displayed copy.
  func handleReaderCoverDismissed() {
    guard currentSession == nil else { return }
    displayedSession = nil
  }

  #if os(macOS)
    func configureWindowOpener(_ handler: @escaping () -> Void) {
      openWindowHandler = handler
    }

    func handleReaderWindowAppear() {
      isReaderWindowVisible = true
    }

    func handleReaderWindowDisappear() {
      isReaderWindowVisible = false
      guard currentSession != nil else {
        displayedSession = nil
        return
      }
      closeReader()
      displayedSession = nil
    }

    func configureReaderCommands(
      state: ReaderCommandState,
      handlers: ReaderCommandHandlers
    ) {
      readerCommandState = state
      readerCommandHandlers = handlers
    }

    func updateReaderCommandState(_ state: ReaderCommandState) {
      readerCommandState = state
    }

    func clearReaderCommands() {
      readerCommandState = ReaderCommandState()
      readerCommandHandlers = nil
    }

    func showReaderSettingsFromCommand() {
      readerCommandHandlers?.showReaderSettings()
    }

    func showBookDetailsFromCommand() {
      readerCommandHandlers?.showBookDetails()
    }

    func showTableOfContentsFromCommand() {
      readerCommandHandlers?.showTableOfContents()
    }

    func showPageJumpFromCommand() {
      readerCommandHandlers?.showPageJump()
    }

    func showSearchFromCommand() {
      readerCommandHandlers?.showSearch()
    }

    func showBookNavigationFromCommand() {
      readerCommandHandlers?.showBookNavigation()
    }

    func setReadingDirectionFromCommand(_ direction: ReadingDirection) {
      readerCommandHandlers?.setReadingDirection(direction)
    }

    func setPageLayoutFromCommand(_ layout: PageLayout) {
      readerCommandHandlers?.setPageLayout(layout)
    }

    func toggleSoloCoverPageFromCommand() {
      readerCommandHandlers?.toggleSoloCoverPage()
    }

    func toggleSoloPageFromCommand(_ pageID: ReaderPageID) {
      readerCommandHandlers?.toggleSoloPage(pageID)
    }

    func sharePageFromCommand(_ pageID: ReaderPageID) {
      readerCommandHandlers?.sharePage(pageID)
    }

    func setRotationFromCommand(_ rotation: ReaderRotation) {
      readerCommandHandlers?.setRotation(rotation)
    }

    func setSplitWidePageModeFromCommand(_ mode: SplitWidePageMode) {
      readerCommandHandlers?.setSplitWidePageMode(mode)
    }

    func toggleContinuousScrollFromCommand() {
      readerCommandHandlers?.toggleContinuousScroll()
    }

    func toggleMangaTranslationFromCommand() {
      readerCommandHandlers?.toggleMangaTranslation()
    }

    func showMangaTranslationSettingsFromCommand() {
      readerCommandHandlers?.showMangaTranslationSettings()
    }

    func showBookmarksFromCommand() {
      readerCommandHandlers?.showBookmarks()
    }

    func toggleBookmarkFromCommand() {
      readerCommandHandlers?.toggleBookmark()
    }

    func returnToPreviousPositionFromCommand() {
      readerCommandHandlers?.returnToPreviousPosition()
    }
  #endif

  private func finishSession(
    _ session: ReaderSession,
    syncVisited: Bool,
    postsContentProjectionChange: Bool,
    endsReaderActivity: Bool
  ) {
    let boundSession = session.boundSession.active
    // Replacing credentials on the same server keeps its instance id, so flushing or
    // syncing visited items here would write the previous account's progress as the
    // new one.
    let persistenceTask = progressOwner?.flushProgress()
    progressOwner?.closeProgress()
    progressOwner = nil

    guard syncVisited, let boundSession else {
      finishReaderActivityIfNeeded(endsReaderActivity, sessionID: session.id)
      return
    }

    if session.incognito {
      logger.debug("⏭️ [Progress/Checkpoint] Skip visited sync: incognito mode enabled")
      finishReaderActivityIfNeeded(endsReaderActivity, sessionID: session.id)
      return
    }

    guard !session.visitedBookIds.isEmpty else {
      finishReaderActivityIfNeeded(endsReaderActivity, sessionID: session.id)
      return
    }

    let bookIds = session.visitedBookIds
    let seriesIds = session.visitedSeriesIds
    Task(priority: .utility) {
      await persistenceTask?.value
      logger.debug(
        "⏳ [Progress/Checkpoint] Wait before syncing visited items: books=\(bookIds.count), series=\(seriesIds.count)"
      )
      let checkpoint = await ReaderProgressDispatchService.shared.captureProgressCheckpoint(
        bookIds: bookIds,
        waitForRecentFlush: true
      )
      logger.debug(
        "📍 [Progress/Checkpoint] Captured before visited sync: entries=\(checkpoint.count)"
      )
      let idle = await ReaderProgressDispatchService.shared.waitUntilCheckpointReached(
        checkpoint,
        timeout: .seconds(6)
      )
      if idle {
        logger.debug(
          "✅ [Progress/Checkpoint] Wait completed before visited sync: entries=\(checkpoint.count)"
        )
      } else {
        logger.warning(
          "⚠️ [Progress/Checkpoint] Wait timed out before visited sync, continuing: books=\(bookIds.count), entries=\(checkpoint.count)"
        )
      }
      if postsContentProjectionChange {
        await ContentProjectionNotifier.postBooksAndSeriesDidChange(
          bookIds: Array(bookIds),
          instanceId: session.instanceId,
          reason: .readingProgress
        )
      }
      await SyncService.syncVisitedItems(
        bookIds: bookIds, seriesIds: seriesIds, session: boundSession)
      if postsContentProjectionChange {
        await DashboardSectionRefreshNotifier.postReadStatusChanged(
          source: .manual,
          reason: "Reader closed after progress sync"
        )
      }
      WidgetDataService.refreshWidgetData()
      if endsReaderActivity {
        await MainActor.run {
          ContentProjectionNotifier.readerDidClose(sessionID: session.id)
          DashboardRefreshCoordinator.shared.readerDidClose(sessionID: session.id)
        }
      }
    }
  }

  private func finishReaderActivityIfNeeded(_ endsReaderActivity: Bool, sessionID: UUID) {
    guard endsReaderActivity else { return }
    ContentProjectionNotifier.readerDidClose(sessionID: sessionID)
    DashboardRefreshCoordinator.shared.readerDidClose(sessionID: sessionID)
  }
}
