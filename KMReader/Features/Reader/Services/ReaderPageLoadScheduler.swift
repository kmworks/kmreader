import Foundation
import ImageIO
import SwiftUI
import UniformTypeIdentifiers
import os

#if os(iOS) || os(tvOS)
  import UIKit
#elseif os(macOS)
  import AppKit
#endif

@MainActor
final class ReaderPageLoadScheduler {
  typealias PresentationInvalidationHandler = @MainActor (ReaderPagePresentationInvalidation) -> Void

  private struct TrackedTaskRecord<Success: Sendable> {
    let token: UUID
    let task: Task<Success, Never>
  }

  private let logger = AppLogger(.reader)
  private let boundSession: BoundReaderSession
  private let pageImageCache = ImageCache()
  private var preloadWindow: ReaderPreloadWindow

  private var readerPages: [ReaderPage] = []
  private var readerPageIndexByID: [ReaderPageID: Int] = [:]
  private var currentPageID: ReaderPageID?
  private var presentationInvalidationHandler: PresentationInvalidationHandler?

  private var preloadedImagesByID: [ReaderPageID: PlatformImage] = [:]
  private var animatedPageStates: [ReaderPageID: Bool] = [:]
  private var animatedPageSourceFileURLs: [ReaderPageID: URL] = [:]
  private var failedImageLoadsByID: [ReaderPageID: ReaderPageLoadFailure] = [:]

  private var downloadingTasks: [ReaderPageID: TrackedTaskRecord<(url: URL?, failure: ReaderPageLoadFailure?)>] = [:]
  private var upscalingTasks: [ReaderPageID: TrackedTaskRecord<URL?>] = [:]
  private var preloadingImageTasks: [ReaderPageID: TrackedTaskRecord<PlatformImage?>] = [:]
  private var lastPreloadStartTime: Date?
  private var preloadWorkerTask: Task<Void, Never>?
  /// Identifies the live worker so a cancelled worker resuming late cannot
  /// clear the handle of its replacement.
  private var preloadWorkerToken: UUID?
  private var preloadWorkerIsThrottling = false
  private var preloadRequested = false
  private var preloadBypassRequested = false
  /// Set under memory pressure so pruning is not immediately undone by queued
  /// lookahead; cleared once the reader moves to another page.
  private var speculativePreloadSuppressed = false
  /// Active on-screen `preloadImage(for:)` callers per page, keyed by per-call
  /// token so cancellation and normal return can both withdraw idempotently.
  /// Tracked separately from `visiblePageIDs` because Webtoon never reports its
  /// full visible set, so memory-pressure cancellation must not abort an
  /// on-screen load.
  private var directLoadTokens: [ReaderPageID: Set<UUID>] = [:]
  /// Highest priority requested for an in-flight load, so a visible request
  /// arriving before the render is registered still promotes it.
  private var loadPriorities: [ReaderPageID: DivinaPdfRenderService.Priority] = [:]
  private var visiblePageIDs: [ReaderPageID] = []

  /// Minimum spacing between preload passes. Requests arriving inside the
  /// window coalesce into one trailing pass instead of being dropped, so fast
  /// page turns never leave the new position without lookahead.
  private static let preloadThrottleInterval: TimeInterval = 0.3

  /// Software-decoded formats (WebP) take several times longer than hardware
  /// JPEG, so lookahead decodes a few pages at once instead of serially.
  private var maxConcurrentPreloads: Int {
    preloadWindow == .lowMemory ? 2 : 3
  }

  init(
    preloadWindow: ReaderPreloadWindow = ReaderPreloadWindow.balanced,
    boundSession: BoundReaderSession
  ) {
    self.preloadWindow = preloadWindow
    self.boundSession = boundSession

    #if os(iOS) || os(tvOS)
      MemoryWarningCenter.shared.addListener(self)
    #endif
  }

  func setPresentationInvalidationHandler(_ handler: PresentationInvalidationHandler?) {
    presentationInvalidationHandler = handler
  }

  func updatePreloadWindow(_ preloadWindow: ReaderPreloadWindow) {
    guard self.preloadWindow != preloadWindow else { return }
    self.preloadWindow = preloadWindow
    cancelPreloadWorker()
    lastPreloadStartTime = nil
    speculativePreloadSuppressed = false

    reconcileInFlightLoads()
    cleanupDistantImagesAroundCurrentPage()
  }

  /// Pages whose in-flight loads are still wanted: active on-screen waiters,
  /// the visible set, and — unless memory pressure suppressed lookahead — the
  /// keep window around the committed position.
  private func wantedInFlightPageIDs() -> Set<ReaderPageID> {
    var wanted = Set(directLoadTokens.keys)
    wanted.formUnion(visiblePageIDs)
    if !speculativePreloadSuppressed {
      wanted.formUnion(
        pageWindowEntries(
          around: currentPageID,
          before: preloadWindow.keepRangeBefore,
          after: preloadWindow.keepRangeAfter
        ).map(\.pageID)
      )
      wanted.formUnion(prioritizedPageIDs(around: visiblePageIDs))
    }
    return wanted
  }

  /// Cancels in-flight loads that fell outside the wanted set as the committed
  /// position, visible set, preload profile, or memory-pressure state changed.
  private func reconcileInFlightLoads() {
    let wanted = wantedInFlightPageIDs()
    cancelTrackedTasksOutsideWindow(&downloadingTasks, keeping: wanted)
    cancelTrackedTasksOutsideWindow(&upscalingTasks, keeping: wanted)
    cancelTrackedTasksOutsideWindow(&preloadingImageTasks, keeping: wanted)
    loadPriorities = loadPriorities.filter { wanted.contains($0.key) }
  }

  func updateReaderPages(_ readerPages: [ReaderPage]) {
    self.readerPages = readerPages
    var indexMap: [ReaderPageID: Int] = [:]
    indexMap.reserveCapacity(readerPages.count)
    for (index, readerPage) in readerPages.enumerated() {
      indexMap[readerPage.id] = index
    }
    readerPageIndexByID = indexMap

    if let currentPageID, readerPageIndexByID[currentPageID] == nil {
      self.currentPageID = readerPages.first?.id
    }
  }

  func updateCurrentPageID(_ pageID: ReaderPageID?) {
    let resolved: ReaderPageID?
    if let pageID, readerPageIndexByID[pageID] != nil {
      resolved = pageID
    } else {
      resolved = readerPages.first?.id
    }
    let didMove = resolved != currentPageID
    if didMove {
      speculativePreloadSuppressed = false
    }
    currentPageID = resolved
    if didMove {
      reconcileInFlightLoads()
    }
  }

  /// Explicit URL consumers (Webtoon size probes, Share, page-jump preview,
  /// manga translation) hold direct demand just like `preloadImage`, so
  /// reconciliation never cancels them while they are still awaiting.
  func getPageImageFileURL(pageID: ReaderPageID) async -> URL? {
    guard let readerPage = readerPage(for: pageID) else { return nil }
    let token = UUID()
    directLoadTokens[pageID, default: []].insert(token)
    defer { withdrawDirectLoad(token: token, for: pageID) }
    if preloadingImageTasks[pageID] != nil {
      promoteLoadPriority(for: pageID, to: .visible)
    } else {
      await DivinaPdfRenderService.shared.prioritizeVisiblePage(
        instanceId: boundSession.instanceId,
        bookId: readerPage.bookId,
        pageNumber: readerPage.page.number
      )
    }
    return await withTaskCancellationHandler {
      await getPageImageFileURL(for: readerPage, priority: .visible).url
    } onCancel: {
      Task { @MainActor [weak self] in
        self?.withdrawDirectLoad(token: token, for: pageID)
      }
    }
  }

  func preloadedImage(for pageID: ReaderPageID) -> PlatformImage? {
    preloadedImagesByID[pageID]
  }

  func hasPendingImageLoad(for pageID: ReaderPageID) -> Bool {
    preloadingImageTasks[pageID] != nil
      || downloadingTasks[pageID] != nil
      || upscalingTasks[pageID] != nil
  }

  func hasFailedImageLoad(for pageID: ReaderPageID) -> Bool {
    failedImageLoadsByID[pageID] != nil
  }

  func imageLoadFailure(for pageID: ReaderPageID) -> ReaderPageLoadFailure? {
    failedImageLoadsByID[pageID]
  }

  func retryImageLoad(for pageID: ReaderPageID) {
    failedImageLoadsByID.removeValue(forKey: pageID)
    invalidatePresentation(.pages([pageID]))
    Task { [weak self] in
      _ = await self?.preloadImage(for: pageID)
    }
  }

  func prioritizeVisiblePageLoads(for pageIDs: [ReaderPageID]) {
    if pageIDs != visiblePageIDs {
      speculativePreloadSuppressed = false
    }
    visiblePageIDs = pageIDs
    reconcileInFlightLoads()
    guard !pageIDs.isEmpty else { return }
    requestPreload(bypassThrottle: true)
  }

  func preloadPages(bypassThrottle: Bool = false) async {
    requestPreload(bypassThrottle: bypassThrottle)
  }

  private func requestPreload(bypassThrottle: Bool) {
    guard !speculativePreloadSuppressed else { return }
    preloadRequested = true
    if bypassThrottle {
      preloadBypassRequested = true
    }
    if preloadWorkerTask != nil {
      // A visible-page request must not wait out a pending throttle sleep.
      guard bypassThrottle, preloadWorkerIsThrottling else { return }
      cancelPreloadWorker()
      preloadRequested = true
      preloadBypassRequested = true
    }

    let token = UUID()
    preloadWorkerToken = token
    preloadWorkerTask = Task { [weak self] in
      guard let self else { return }
      defer {
        if self.preloadWorkerToken == token {
          self.preloadWorkerToken = nil
          self.preloadWorkerTask = nil
          self.preloadWorkerIsThrottling = false
        }
      }

      while !Task.isCancelled, self.preloadRequested {
        let bypass = self.preloadBypassRequested
        self.preloadRequested = false
        self.preloadBypassRequested = false

        let delay = bypass ? 0 : self.remainingThrottleDelay()
        if delay > 0 {
          self.preloadWorkerIsThrottling = true
          try? await Task.sleep(for: .seconds(delay))
        }
        guard !Task.isCancelled, self.preloadWorkerToken == token else { return }
        self.preloadWorkerIsThrottling = false

        // Requests that arrived during the sleep fold into this pass.
        self.preloadRequested = false
        self.preloadBypassRequested = false
        self.lastPreloadStartTime = Date()
        await self.runPreloadPass()
        guard !Task.isCancelled else { return }
        // Prune after every pass so sustained page turns cannot outgrow the keep window.
        self.cleanupDistantImagesAroundCurrentPage()
      }
    }
  }

  private func remainingThrottleDelay() -> TimeInterval {
    guard let last = lastPreloadStartTime else { return 0 }
    return max(0, Self.preloadThrottleInterval - Date().timeIntervalSince(last))
  }

  private func cancelPreloadWorker() {
    preloadWorkerToken = nil
    preloadWorkerTask?.cancel()
    preloadWorkerTask = nil
    preloadWorkerIsThrottling = false
    preloadRequested = false
    preloadBypassRequested = false
  }

  private func runPreloadPass() async {
    let anchorPageID = currentPageID
    var pending = prioritizedPreloadPageIDs().filter { isSpeculativePreloadCandidate($0) }[...]
    guard !pending.isEmpty else { return }

    let limit = maxConcurrentPreloads
    await withTaskGroup(of: Void.self) { group in
      var inFlight = 0
      while inFlight < limit {
        guard let pageID = nextPendingPageID(from: &pending) else { break }
        inFlight += 1
        group.addTask { [weak self] in
          await self?.preloadSpeculativeImage(for: pageID)
        }
      }

      while inFlight > 0 {
        guard await group.next() != nil else { break }
        inFlight -= 1
        // The reader moved: drop stale lookahead and let the outer loop rebuild
        // priorities around the new position. In-flight decodes that are still
        // relevant keep running and dedupe via `preloadingImageTasks`.
        guard !Task.isCancelled, currentPageID == anchorPageID else {
          group.cancelAll()
          return
        }
        while inFlight < limit {
          guard let pageID = nextPendingPageID(from: &pending) else { break }
          inFlight += 1
          group.addTask { [weak self] in
            await self?.preloadSpeculativeImage(for: pageID)
          }
        }
      }
    }
  }

  private func nextPendingPageID(from pending: inout ArraySlice<ReaderPageID>) -> ReaderPageID? {
    while let pageID = pending.popFirst() {
      if isSpeculativePreloadCandidate(pageID) { return pageID }
    }
    return nil
  }

  /// Failed pages stay out of speculative lookahead; they reload only through
  /// `retryImageLoad`, which clears the recorded failure first.
  private func isSpeculativePreloadCandidate(_ pageID: ReaderPageID) -> Bool {
    preloadedImagesByID[pageID] == nil && failedImageLoadsByID[pageID] == nil
  }

  /// Preload order around the committed position: visible pages first, then
  /// forward pages (the direction readers overwhelmingly move), then backward
  /// pages. Software-decoded WebP makes this ordering visible — decoding the
  /// backward half of the window first stalls the very next page turn.
  private func prioritizedPreloadPageIDs() -> [ReaderPageID] {
    guard let centerID = currentPageID, let centerIndex = pageIndex(for: centerID), !readerPages.isEmpty
    else { return [] }

    var ordered: [ReaderPageID] = []
    var seen: Set<ReaderPageID> = []
    func append(_ pageID: ReaderPageID) {
      guard seen.insert(pageID).inserted else { return }
      ordered.append(pageID)
    }

    for pageID in visiblePageIDs {
      append(pageID)
    }
    append(centerID)

    let lastIndex = readerPages.count - 1
    let forwardEnd = min(centerIndex + preloadWindow.preloadAfter, lastIndex)
    if centerIndex + 1 <= forwardEnd {
      for index in (centerIndex + 1)...forwardEnd {
        append(readerPages[index].id)
      }
    }

    let backwardStart = max(centerIndex - preloadWindow.preloadBefore, 0)
    if centerIndex - 1 >= backwardStart {
      for index in stride(from: centerIndex - 1, through: backwardStart, by: -1) {
        append(readerPages[index].id)
      }
    }
    return ordered
  }

  func cleanupDistantImagesAroundCurrentPage() {
    var keepPageIDs = Set(
      pageWindowEntries(
        around: currentPageID,
        before: preloadWindow.keepRangeBefore,
        after: preloadWindow.keepRangeAfter
      ).map(\.pageID)
    )
    keepPageIDs.formUnion(visiblePageIDs)
    guard !keepPageIDs.isEmpty else { return }

    let imageKeysToRemove = preloadedImagesByID.keys.filter { !keepPageIDs.contains($0) }
    for key in imageKeysToRemove {
      clearPreloadedImage(for: key)
    }

    let animatedKeysToRemove = Set(animatedPageStates.keys)
      .union(animatedPageSourceFileURLs.keys)
      .filter { !keepPageIDs.contains($0) }

    for key in animatedKeysToRemove {
      updateAnimatedPresentation(knownAnimatedState: nil, sourceFileURL: nil, for: key)
    }
  }

  /// Drop decoded bitmaps for every page outside the visible set, keeping
  /// only what's strictly required to render the current screen. More
  /// aggressive than `cleanupDistantImagesAroundCurrentPage` (which keeps
  /// the full `keepRangeBefore`/`keepRangeAfter` keep-window of ~10 pages)
  /// because this is invoked under memory pressure, when iOS would
  /// otherwise reclaim the view tree and force a full reader rebuild.
  ///
  /// The on-disk image cache survives this prune untouched; the next
  /// preload cycle (driven by the next page change) re-decodes the keep
  /// window from disk transparently. Falls back to keeping `currentPageID`
  /// when `visiblePageIDs` is unexpectedly empty so the user never loses
  /// the page they're actively reading.
  func pruneToVisiblePagesOnly() {
    var keepPageIDs = Set(visiblePageIDs)
    if keepPageIDs.isEmpty, let currentPageID {
      keepPageIDs.insert(currentPageID)
    }

    // Stop queued and in-flight lookahead so it cannot immediately refill what
    // this prune just released; on-screen loads keep running.
    cancelPreloadWorker()
    speculativePreloadSuppressed = true
    var protectedPageIDs = keepPageIDs
    protectedPageIDs.formUnion(directLoadTokens.keys)
    cancelTrackedTasksOutsideWindow(&downloadingTasks, keeping: protectedPageIDs)
    cancelTrackedTasksOutsideWindow(&upscalingTasks, keeping: protectedPageIDs)
    cancelTrackedTasksOutsideWindow(&preloadingImageTasks, keeping: protectedPageIDs)

    let imageKeysToRemove = preloadedImagesByID.keys.filter { !keepPageIDs.contains($0) }
    for key in imageKeysToRemove {
      clearPreloadedImage(for: key)
    }

    let animatedKeysToRemove = Set(animatedPageStates.keys)
      .union(animatedPageSourceFileURLs.keys)
      .filter { !keepPageIDs.contains($0) }

    for key in animatedKeysToRemove {
      updateAnimatedPresentation(knownAnimatedState: nil, sourceFileURL: nil, for: key)
    }

    logger.debug(
      "🧹 [Reader/Memory] Pruned to visible pages: kept=\(keepPageIDs.count), removed=\(imageKeysToRemove.count)"
    )
  }

  func isAnimatedPage(for pageID: ReaderPageID) -> Bool {
    animatedPageStates[pageID] == true
  }

  func shouldPrepareAnimatedPlayback(for pageID: ReaderPageID) -> Bool {
    animatedPageStates[pageID] != false
  }

  func animatedSourceFileURL(for pageID: ReaderPageID) -> URL? {
    guard animatedPageStates[pageID] == true else { return nil }
    guard let fileURL = animatedPageSourceFileURLs[pageID] else { return nil }
    guard FileManager.default.fileExists(atPath: fileURL.path) else { return nil }
    return fileURL
  }

  func prepareAnimatedPagePlaybackURL(pageID: ReaderPageID) async {
    guard let pageIndex = pageIndex(for: pageID) else { return }
    await prepareAnimatedPagePlaybackURL(pageIndex: pageIndex)
  }

  /// Loads a page that is on screen now. Registered as direct demand so memory
  /// pressure never cancels it, even in Webtoon where `visiblePageIDs` is
  /// incomplete.
  func preloadImage(for pageID: ReaderPageID) async -> PlatformImage? {
    let token = UUID()
    directLoadTokens[pageID, default: []].insert(token)
    defer { withdrawDirectLoad(token: token, for: pageID) }
    return await withTaskCancellationHandler {
      await loadImage(for: pageID, priority: .visible)
    } onCancel: {
      Task { @MainActor [weak self] in
        self?.withdrawDirectLoad(token: token, for: pageID)
      }
    }
  }

  /// Drops one on-screen waiter and reconciles in-flight work, so a page whose
  /// last waiter withdrew is cancelled once nothing else wants it.
  private func withdrawDirectLoad(token: UUID, for pageID: ReaderPageID) {
    guard var tokens = directLoadTokens[pageID], tokens.remove(token) != nil else { return }
    if !tokens.isEmpty {
      directLoadTokens[pageID] = tokens
      return
    }
    directLoadTokens.removeValue(forKey: pageID)
    reconcileInFlightLoads()
  }

  private func promoteLoadPriority(
    for pageID: ReaderPageID,
    to priority: DivinaPdfRenderService.Priority
  ) {
    let previous = loadPriorities[pageID]
    let effective = min(previous ?? priority, priority)
    loadPriorities[pageID] = effective
    // Dispatch only on an actual transition to visible so repeated visible
    // loads (including non-PDF pages) do not spawn redundant hops.
    guard effective == .visible, previous != .visible, let pageIndex = pageIndex(for: pageID),
      let readerPage = readerPage(at: pageIndex)
    else { return }
    Task {
      await DivinaPdfRenderService.shared.prioritizeVisiblePage(
        instanceId: boundSession.instanceId,
        bookId: readerPage.bookId,
        pageNumber: readerPage.page.number
      )
    }
  }

  /// Lookahead load for a page that is not on screen yet. Checked on the main
  /// actor so a task cancelled before it starts registers no new work, and
  /// skipped while memory pressure suppresses lookahead or after a failure.
  func preloadSpeculativeImage(for pageID: ReaderPageID) async {
    guard !Task.isCancelled,
      !speculativePreloadSuppressed,
      isSpeculativePreloadCandidate(pageID)
    else { return }
    _ = await loadImage(for: pageID, priority: .lookahead)
  }

  private func loadImage(
    for pageID: ReaderPageID,
    priority: DivinaPdfRenderService.Priority
  ) async -> PlatformImage? {
    if let cached = preloadedImagesByID[pageID] {
      return cached
    }
    // A recorded failure is terminal until `retryImageLoad` clears it: neither
    // visible nor speculative callers may restart the load implicitly.
    guard failedImageLoadsByID[pageID] == nil else { return nil }

    guard let readerPage = readerPage(for: pageID) else {
      return nil
    }

    promoteLoadPriority(for: pageID, to: priority)

    if let existingTask = preloadingImageTasks[pageID] {
      return await existingTask.task.value
    }

    let taskToken = UUID()
    let preloadTask = Task<PlatformImage?, Never> { [weak self] in
      guard let self, !Task.isCancelled else { return nil }
      let (image, animatedSourceFileURL, failure) = await self.preloadDecodedPageImage(
        for: readerPage,
        priority: priority
      )
      guard !Task.isCancelled else { return nil }

      self.updateAnimatedPresentation(
        knownAnimatedState: animatedSourceFileURL != nil,
        sourceFileURL: animatedSourceFileURL,
        for: pageID
      )
      guard let image else {
        // A nil failure means the load was cancelled (e.g. the reader's login ended),
        // not that the page is broken.
        if let failure {
          self.markImageLoadFailed(for: pageID, failure: failure)
        }
        return nil
      }

      self.setPreloadedImage(image, for: pageID)
      return image
    }

    preloadingImageTasks[pageID] = TrackedTaskRecord(token: taskToken, task: preloadTask)
    let image = await preloadTask.value
    removeTrackedTaskIfCurrent(for: pageID, token: taskToken, from: &preloadingImageTasks)
    if preloadingImageTasks[pageID] == nil {
      loadPriorities.removeValue(forKey: pageID)
    }
    return image
  }

  func clearPreloadedImages() {
    cancelPreloadWorker()
    lastPreloadStartTime = nil
    speculativePreloadSuppressed = false

    for (_, taskRecord) in downloadingTasks {
      taskRecord.task.cancel()
    }
    downloadingTasks.removeAll()

    for (_, taskRecord) in upscalingTasks {
      taskRecord.task.cancel()
    }
    upscalingTasks.removeAll()

    for (_, taskRecord) in preloadingImageTasks {
      taskRecord.task.cancel()
    }
    preloadingImageTasks.removeAll()

    preloadedImagesByID.removeAll()
    animatedPageStates.removeAll()
    animatedPageSourceFileURLs.removeAll()
    failedImageLoadsByID.removeAll()
    loadPriorities.removeAll()
    invalidatePresentation(.all)
    logger.debug("🗑️ Cleared all preloaded images and cancelled tasks")
  }

  func resetForBookLoad() {
    clearPreloadedImages()
    readerPages.removeAll()
    readerPageIndexByID.removeAll()
    currentPageID = nil
    visiblePageIDs.removeAll()
  }

  private func pageIndex(for pageID: ReaderPageID) -> Int? {
    readerPageIndexByID[pageID]
  }

  private func readerPage(at pageIndex: Int) -> ReaderPage? {
    guard pageIndex >= 0 && pageIndex < readerPages.count else { return nil }
    return readerPages[pageIndex]
  }

  private func readerPage(for pageID: ReaderPageID) -> ReaderPage? {
    guard let pageIndex = pageIndex(for: pageID) else { return nil }
    return readerPage(at: pageIndex)
  }

  private func readerPageID(forPageIndex pageIndex: Int) -> ReaderPageID? {
    guard pageIndex >= 0 && pageIndex < readerPages.count else { return nil }
    return readerPages[pageIndex].id
  }

  private func pageWindowEntries(around pageID: ReaderPageID?, before: Int, after: Int)
    -> [(index: Int, pageID: ReaderPageID)]
  {
    guard let pageID, let centerIndex = pageIndex(for: pageID), !readerPages.isEmpty else { return [] }
    let lowerIndex = max(centerIndex - max(before, 0), 0)
    let upperIndex = min(centerIndex + max(after, 0), max(readerPages.count - 1, 0))
    guard lowerIndex <= upperIndex else { return [] }

    return readerPages[lowerIndex...upperIndex].enumerated().map { offset, readerPage in
      (index: lowerIndex + offset, pageID: readerPage.id)
    }
  }

  private func prioritizedPageIDs(around pageIDs: [ReaderPageID]) -> Set<ReaderPageID> {
    var keepPageIDs = Set(pageIDs)
    for pageID in pageIDs {
      keepPageIDs.formUnion(
        pageWindowEntries(
          around: pageID,
          before: preloadWindow.preloadBefore,
          after: preloadWindow.preloadAfter
        ).map(\.pageID)
      )
    }
    return keepPageIDs
  }

  private func setPreloadedImage(_ image: PlatformImage, for pageID: ReaderPageID) {
    failedImageLoadsByID.removeValue(forKey: pageID)
    preloadedImagesByID[pageID] = image
    invalidatePresentation(.pages([pageID]))
  }

  private func markImageLoadFailed(for pageID: ReaderPageID, failure: ReaderPageLoadFailure) {
    failedImageLoadsByID[pageID] = failure
    invalidatePresentation(.pages([pageID]))
  }

  private func clearPreloadedImage(for pageID: ReaderPageID) {
    guard preloadedImagesByID.removeValue(forKey: pageID) != nil else { return }
    invalidatePresentation(.pages([pageID]))
  }

  private func invalidatePresentation(_ invalidation: ReaderPagePresentationInvalidation) {
    presentationInvalidationHandler?(invalidation)
  }

  private func removeTrackedTaskIfCurrent<Success: Sendable>(
    for pageID: ReaderPageID,
    token: UUID,
    from tasks: inout [ReaderPageID: TrackedTaskRecord<Success>]
  ) {
    guard tasks[pageID]?.token == token else { return }
    tasks.removeValue(forKey: pageID)
  }

  private func cancelTrackedTasksOutsideWindow<Success: Sendable>(
    _ tasks: inout [ReaderPageID: TrackedTaskRecord<Success>],
    keeping keepPageIDs: Set<ReaderPageID>
  ) {
    let stalePageIDs = tasks.keys.filter { !keepPageIDs.contains($0) }
    for pageID in stalePageIDs {
      tasks[pageID]?.task.cancel()
      tasks.removeValue(forKey: pageID)
    }
  }

  nonisolated private static func detectAnimatedState(for page: BookPage, fileURL: URL) -> Bool {
    guard page.isAnimatedImageCandidate else { return false }
    return AnimatedImageSupport.isAnimatedImageFile(at: fileURL)
  }

  /// Takes the resolved immutable `ReaderPage` rather than an index so a
  /// segment prepend during a suspension cannot shift the lookup onto another
  /// book's page.
  private func getPageImageFileURL(
    for readerPage: ReaderPage,
    priority: DivinaPdfRenderService.Priority
  ) async -> (url: URL?, failure: ReaderPageLoadFailure?) {
    let pageID = readerPage.id
    let page = readerPage.page
    let currentBookId = readerPage.bookId

    if let existingTask = downloadingTasks[pageID] {
      logger.debug("⏳ Waiting for existing download task for page \(page.number) for book \(currentBookId)")
      let result = await existingTask.task.value
      if result.url != nil {
        return result
      }
      guard !Task.isCancelled else { return (nil, nil) }
      if let cachedFileURL = await getCachedImageFileURL(for: readerPage) {
        return (cachedFileURL, nil)
      }
      return (nil, result.failure)
    }

    guard !Task.isCancelled else { return (nil, nil) }

    let taskToken = UUID()
    let loadTask = Task<(url: URL?, failure: ReaderPageLoadFailure?), Never> {
      guard !Task.isCancelled else { return (nil, nil) }

      var failure: ReaderPageLoadFailure?

      do {
        switch try await BookContentStore.shared.localPageContent(
          instanceId: boundSession.instanceId,
          bookId: currentBookId,
          page: page
        ) {
        case .image(let offlineURL):
          self.logger.debug("✅ Using offline downloaded image for page \(page.number) for book \(currentBookId)")
          return (offlineURL, nil)
        case .pdf(let documentURL):
          // Read the retained priority here, after the content lookup, so a
          // visible join during that lookup is honored.
          let effectivePriority = self.retainedPriority(for: pageID, fallback: priority)
          let renderedURL = await DivinaPdfRenderService.shared.renderedPageURL(
            instanceId: boundSession.instanceId,
            bookId: currentBookId,
            documentURL: documentURL,
            pageNumber: page.number,
            priority: effectivePriority
          )
          guard !Task.isCancelled else { return (nil, nil) }
          if let renderedURL {
            self.logger.debug("✅ Rendered PDF page \(page.number) on demand for book \(currentBookId)")
            return (renderedURL, nil)
          }
        case nil:
          break
        }
      } catch {
        failure = .readDownloadFailed
      }

      guard !Task.isCancelled else { return (nil, nil) }

      if let cachedFileURL = await self.getCachedImageFileURL(for: readerPage) {
        self.logger.debug("✅ Using cached image for page \(page.number) for book \(currentBookId)")
        return (cachedFileURL, nil)
      }

      if AppConfig.isOffline {
        self.logger.error("❌ Missing offline page \(page.number) for book \(currentBookId)")
        return (nil, failure ?? .offlineUnavailable)
      }

      guard AppConfig.capabilities.canStreamPages else {
        self.logger.warning("⛔️ Page streaming not permitted for book \(currentBookId)")
        return (nil, failure ?? .permissionDenied)
      }

      self.logger.info("📥 Downloading page \(page.number) for book \(currentBookId)")

      do {
        guard let remoteURL = self.resolvedDownloadURL(for: page, bookId: currentBookId) else {
          self.logger.error("❌ Unable to resolve download URL for page \(page.number) in book \(currentBookId)")
          return (nil, failure ?? .unknown)
        }

        let result = try await BookService.downloadImageResource(
          at: remoteURL, session: boundSession.require())
        guard !Task.isCancelled else { return (nil, nil) }

        let data = result.data
        let dataSize = ByteCountFormatter.string(fromByteCount: Int64(data.count), countStyle: .binary)
        self.logger.info(
          "✅ Downloaded page \(page.number) successfully (\(dataSize)) for book \(currentBookId)"
        )

        await self.pageImageCache.storeImageData(
          data,
          bookId: currentBookId,
          page: page
        )

        if let fileURL = await self.getCachedImageFileURL(for: readerPage) {
          self.logger.debug("💾 Saved page \(page.number) to disk cache for book \(currentBookId)")
          return (fileURL, nil)
        }

        self.logger.error(
          "❌ Failed to get file URL after saving page \(page.number) to cache for book \(currentBookId)"
        )
        return (nil, failure ?? .unknown)
      } catch is CancellationError {
        return (nil, nil)
      } catch {
        self.logger.error("❌ Failed to download page \(page.number) for book \(currentBookId): \(error)")
        return (nil, Self.loadFailure(for: error) ?? failure ?? .unknown)
      }
    }

    downloadingTasks[pageID] = TrackedTaskRecord(token: taskToken, task: loadTask)
    let result = await loadTask.value
    removeTrackedTaskIfCurrent(for: pageID, token: taskToken, from: &downloadingTasks)
    return result
  }

  private func retainedPriority(
    for pageID: ReaderPageID,
    fallback: DivinaPdfRenderService.Priority
  ) -> DivinaPdfRenderService.Priority {
    min(fallback, loadPriorities[pageID] ?? fallback)
  }

  nonisolated private static func loadFailure(for error: Error) -> ReaderPageLoadFailure? {
    guard let apiError = error as? APIError else { return nil }
    switch apiError {
    case .serverError(let code, _, _, _, _), .httpError(let code, _, _, _, _):
      return .serverError(code)
    case .networkError(let underlying, _):
      if let appError = underlying as? AppErrorType {
        return .networkError(appError.description)
      }
      return .networkError(underlying.localizedDescription)
    case .forbidden:
      return .permissionDenied
    default:
      return nil
    }
  }

  private func getCachedImageFileURL(for readerPage: ReaderPage) async -> URL? {
    if await pageImageCache.hasImage(bookId: readerPage.bookId, page: readerPage.page) {
      return pageImageCache.imageFileURL(bookId: readerPage.bookId, page: readerPage.page)
    }
    return nil
  }

  /// Decode budget in multiples of the current screen width; 2 keeps
  /// downsampled pages sharp through a 2× zoom.
  private static let pageDecodeZoomHeadroom: CGFloat = 2

  private var mainScreenPixelSize: CGSize? {
    #if os(iOS) || os(tvOS)
      return ReaderUpscaleDecision.screenPixelSize(for: UIScreen.main)
    #elseif os(macOS)
      guard let mainScreen = NSScreen.main else { return nil }
      return ReaderUpscaleDecision.screenPixelSize(for: mainScreen)
    #endif
  }

  /// Short-edge pixel budget for decoded pages. A short-edge cap serves both
  /// fit-screen (paged) and fit-width (webtoon) display and survives 90°
  /// rotation, which swaps the binding axis.
  private var pageShortEdgeCapPixels: CGFloat {
    (mainScreenPixelSize?.width ?? .infinity) * Self.pageDecodeZoomHeadroom
  }

  private func loadImageFromFile(fileURL: URL) async -> PlatformImage? {
    let shortEdgeCapPixels = pageShortEdgeCapPixels
    let downsampled = await Task.detached(priority: .userInitiated) {
      await ImageDecodeHelper.decodeDownsampledIfNeeded(
        at: fileURL, shortEdgePixels: shortEdgeCapPixels)
    }.value
    if let downsampled {
      logger.debug(
        "🔽 [Decode] Downsampled \(fileURL.lastPathComponent) to shortEdge≤\(Int(shortEdgeCapPixels))px"
      )
      return downsampled
    }

    let image = await Task.detached(priority: .userInitiated) {
      #if os(macOS)
        return NSImage(contentsOf: fileURL)
      #else
        return UIImage(contentsOfFile: fileURL.path)
      #endif
    }.value

    guard let image else { return nil }
    return await ImageDecodeHelper.decodeForDisplay(image)
  }

  private func loadPosterImageFromAnimatedFile(fileURL: URL) async -> PlatformImage? {
    let image = await Task.detached(priority: .userInitiated) { () -> PlatformImage? in
      AnimatedImageSupport.posterImage(from: fileURL)
    }.value

    guard let image else { return nil }
    return await ImageDecodeHelper.decodeForDisplay(image)
  }

  private func preloadDecodedPageImage(
    for readerPage: ReaderPage,
    priority: DivinaPdfRenderService.Priority
  ) async -> (
    image: PlatformImage?, animatedSourceFileURL: URL?, failure: ReaderPageLoadFailure?
  ) {
    let page = readerPage.page

    let (sourceFileURL, failure) = await getPageImageFileURL(
      for: readerPage, priority: priority)
    guard let sourceFileURL else {
      return (nil, nil, failure)
    }
    guard !Task.isCancelled else { return (nil, nil, nil) }

    // Header-only probe, but it still opens the file: keep it off the main actor.
    let isAnimated: Bool
    if page.isAnimatedImageCandidate {
      isAnimated = await Task.detached(priority: .userInitiated) {
        AnimatedImageSupport.isAnimatedImageFile(at: sourceFileURL)
      }.value
    } else {
      isAnimated = false
    }
    let animatedSourceFileURL = isAnimated ? sourceFileURL : nil
    if isAnimated {
      if let posterImage = await loadPosterImageFromAnimatedFile(fileURL: sourceFileURL) {
        return (posterImage, animatedSourceFileURL, nil)
      }

      let fallbackImage = await loadImageFromFile(fileURL: sourceFileURL)
      return (fallbackImage, animatedSourceFileURL, fallbackImage == nil ? .unknown : nil)
    }

    let preferredFileURL = await preferredDisplayImageFileURL(
      page: page,
      pageID: readerPage.id,
      sourceFileURL: sourceFileURL,
      isAnimated: isAnimated
    )

    if let image = await loadImageFromFile(fileURL: preferredFileURL) {
      return (image, animatedSourceFileURL, nil)
    }

    // A PDF generation change during upscaling sweeps the original page file
    // too; re-resolve once under the new generation instead of failing.
    if !Task.isCancelled, !FileManager.default.fileExists(atPath: sourceFileURL.path) {
      let (refreshedURL, refreshFailure) = await getPageImageFileURL(
        for: readerPage, priority: priority)
      guard !Task.isCancelled else { return (nil, nil, nil) }
      if let refreshedURL, let image = await loadImageFromFile(fileURL: refreshedURL) {
        return (image, animatedSourceFileURL, nil)
      }
      if let refreshFailure {
        return (nil, animatedSourceFileURL, refreshFailure)
      }
    }

    if preferredFileURL != sourceFileURL {
      logger.debug(
        "⏭️ [Upscale] Fallback to original file for page \(page.number + 1) because @2x decode failed"
      )
      let fallbackImage = await loadImageFromFile(fileURL: sourceFileURL)
      return (fallbackImage, animatedSourceFileURL, fallbackImage == nil ? .unknown : nil)
    }

    return (nil, animatedSourceFileURL, .unknown)
  }

  private func preferredDisplayImageFileURL(
    page: BookPage,
    pageID: ReaderPageID,
    sourceFileURL: URL,
    isAnimated: Bool
  ) async -> URL {
    guard !isAnimated else { return sourceFileURL }

    let mode = AppConfig.imageUpscalingMode
    guard mode != .disabled else { return sourceFileURL }

    guard let sourcePixelSize = Self.sourcePixelSize(page: page, fileURL: sourceFileURL) else {
      logger.debug("⏭️ [Upscale] Skip page \(page.number + 1): unable to resolve source size")
      return sourceFileURL
    }

    let autoTriggerScale = CGFloat(AppConfig.imageUpscaleAutoTriggerScale)
    guard let screenPixelSize = mainScreenPixelSize else {
      logger.debug("⏭️ [Upscale] Skip page \(page.number + 1): unable to resolve current screen")
      return sourceFileURL
    }

    let decision = ReaderUpscaleDecision.evaluate(
      mode: mode,
      sourcePixelSize: sourcePixelSize,
      screenPixelSize: screenPixelSize,
      autoTriggerScale: autoTriggerScale
    )
    guard decision.shouldUpscale else {
      let skipReasonText = Self.upscaleSkipReasonText(decision.reason)
      logger.debug(
        String(
          format:
            "⏭️ [Upscale] Skip page %d: reason=%@ requiredScale=%.2f source=%dx%d screen=%dx%d auto=%.2f",
          page.number + 1,
          skipReasonText,
          decision.requiredScale,
          Int(sourcePixelSize.width),
          Int(sourcePixelSize.height),
          Int(screenPixelSize.width),
          Int(screenPixelSize.height),
          autoTriggerScale
        )
      )
      return sourceFileURL
    }

    let upscaledFileURLs = Self.upscaledImageFileURLs(from: sourceFileURL)
    if let cachedUpscaledURL = upscaledFileURLs.first(where: { FileManager.default.fileExists(atPath: $0.path) }) {
      logger.debug("✅ [Upscale] Use cached @2x page \(page.number + 1): \(cachedUpscaledURL.lastPathComponent)")
      return cachedUpscaledURL
    }

    if let existingTask = upscalingTasks[pageID] {
      logger.debug("⏳ [Upscale] Await running upscale task for page \(page.number + 1)")
      if let cachedURL = await existingTask.task.value {
        logger.debug("✅ [Upscale] Reuse task result for page \(page.number + 1): \(cachedURL.lastPathComponent)")
        return cachedURL
      }
      logger.debug("⏭️ [Upscale] Running task failed for page \(page.number + 1), use source")
      return sourceFileURL
    }

    let pageNumber = page.number
    // For local PDFs, capture the render generation so an upscale finishing
    // after a sweep cannot repopulate `@2x` into the new generation.
    let instanceId = boundSession.instanceId
    let pdfGenerationStamp = await DivinaPdfRenderService.shared.currentGenerationStamp(
      instanceId: instanceId,
      bookId: pageID.bookId
    )
    guard !Task.isCancelled else { return sourceFileURL }
    logger.debug(
      String(
        format: "🚀 [Upscale] Queue page %d: mode=%@ requiredScale=%.2f source=%dx%d",
        pageNumber + 1,
        mode.rawValue,
        decision.requiredScale,
        Int(sourcePixelSize.width),
        Int(sourcePixelSize.height)
      )
    )

    let taskToken = UUID()
    let upscaleTask = Task<URL?, Never>.detached(priority: .userInitiated) {
      [sourceFileURL, upscaledFileURLs, pageNumber] in
      let logger = AppLogger(.reader)

      guard !Task.isCancelled else { return nil }

      if let cachedUpscaledURL = upscaledFileURLs.first(where: { FileManager.default.fileExists(atPath: $0.path) }) {
        logger.debug("✅ [Upscale] Use cached @2x page \(pageNumber + 1): \(cachedUpscaledURL.lastPathComponent)")
        return cachedUpscaledURL
      }

      guard let sourceCGImage = Self.readCGImage(from: sourceFileURL) else {
        logger.debug("⏭️ [Upscale] Skip page \(pageNumber + 1): failed to decode source CGImage")
        return nil
      }

      let startedAt = Date()
      guard let output = await ReaderUpscaleModelManager.shared.process(sourceCGImage) else {
        logger.debug("⏭️ [Upscale] Skip page \(pageNumber + 1): model processing returned nil")
        return nil
      }
      guard !Task.isCancelled else { return nil }

      guard
        let staged = Self.stageUpscaledCGImage(
          output,
          sourceFileURL: sourceFileURL,
          targetFileURLs: upscaledFileURLs,
          logger: logger
        )
      else {
        logger.error(
          "❌ [Upscale] Failed to stage @2x page \(pageNumber + 1): source=\(sourceFileURL.lastPathComponent)"
        )
        return nil
      }
      defer { try? FileManager.default.removeItem(at: staged.stagingURL) }

      guard
        let persistedURL = await DivinaPdfRenderService.shared.publishDerivedPageFile(
          stagingURL: staged.stagingURL,
          targetURL: staged.targetURL,
          instanceId: instanceId,
          bookId: pageID.bookId,
          expectedGenerationStamp: pdfGenerationStamp
        )
      else {
        logger.debug("⏭️ [Upscale] Drop @2x page \(pageNumber + 1): generation changed or cancelled")
        return nil
      }

      let duration = Date().timeIntervalSince(startedAt)
      logger.debug(
        String(
          format: "💾 [Upscale] Saved page %d @2x in %.2fs -> %@",
          pageNumber + 1,
          duration,
          persistedURL.lastPathComponent
        )
      )
      return persistedURL
    }

    upscalingTasks[pageID] = TrackedTaskRecord(token: taskToken, task: upscaleTask)
    let result = await upscaleTask.value
    removeTrackedTaskIfCurrent(for: pageID, token: taskToken, from: &upscalingTasks)
    if let result {
      logger.debug("✅ [Upscale] Ready page \(pageNumber + 1): \(result.lastPathComponent)")
    } else {
      logger.debug("⏭️ [Upscale] Use source for page \(pageNumber + 1): @2x generation unavailable")
    }
    return result ?? sourceFileURL
  }

  nonisolated private static func sourcePixelSize(page: BookPage, fileURL: URL) -> CGSize? {
    if let width = page.width, let height = page.height, width > 0, height > 0 {
      return CGSize(width: width, height: height)
    }
    return ImageDecodeHelper.displayPixelSize(at: fileURL)
  }

  nonisolated private static func upscaledImageFileURLs(from sourceFileURL: URL) -> [URL] {
    let directory = sourceFileURL.deletingLastPathComponent()
    let baseName = sourceFileURL.deletingPathExtension().lastPathComponent
    let resolvedBaseName = baseName.hasSuffix("@2x") ? baseName : "\(baseName)@2x"

    let sourceExtension = sourceFileURL.pathExtension.lowercased()
    var candidates: [URL] = []

    if !sourceExtension.isEmpty {
      candidates.append(
        directory.appendingPathComponent(resolvedBaseName).appendingPathExtension(sourceExtension)
      )
    } else {
      candidates.append(directory.appendingPathComponent(resolvedBaseName))
    }

    if sourceExtension != "jpg" && sourceExtension != "jpeg" {
      candidates.append(
        directory.appendingPathComponent(resolvedBaseName).appendingPathExtension("jpg")
      )
    }
    if sourceExtension != "png" {
      candidates.append(
        directory.appendingPathComponent(resolvedBaseName).appendingPathExtension("png")
      )
    }

    var seenPaths = Set<String>()
    return candidates.filter { seenPaths.insert($0.path).inserted }
  }

  nonisolated private static func readCGImage(from fileURL: URL) -> CGImage? {
    let options = [kCGImageSourceShouldCache: false] as CFDictionary
    guard let source = CGImageSourceCreateWithURL(fileURL as CFURL, options) else {
      return nil
    }
    return CGImageSourceCreateImageAtIndex(source, 0, options)
  }

  nonisolated private static let supportedDestinationTypeIdentifiers: Set<String> = {
    let identifiers = CGImageDestinationCopyTypeIdentifiers() as? [String] ?? []
    return Set(identifiers.map { $0.lowercased() })
  }()

  nonisolated private static func destinationUTType(for fileURL: URL) -> UTType? {
    let ext = fileURL.pathExtension.lowercased()
    guard !ext.isEmpty else { return nil }
    guard let type = UTType(filenameExtension: ext) else { return nil }
    guard supportedDestinationTypeIdentifiers.contains(type.identifier.lowercased()) else { return nil }
    return type
  }

  nonisolated private static func upscaleSkipReasonText(
    _ reason: ReaderUpscaleDecision.SkipReason?
  ) -> String {
    switch reason {
    case .disabled:
      return "disabled"
    case .belowAutoTriggerScale:
      return "below-auto-trigger-threshold"
    case .invalidSourceSize:
      return "invalid-source-size"
    case nil:
      return "unknown"
    }
  }

  /// Encodes the upscaled image to a staging file beside its final path so
  /// publication can happen atomically on `DivinaPdfRenderService`.
  nonisolated private static func stageUpscaledCGImage(
    _ image: CGImage,
    sourceFileURL: URL,
    targetFileURLs: [URL],
    logger: AppLogger
  ) -> (stagingURL: URL, targetURL: URL)? {
    let fileManager = FileManager.default
    guard let targetDirectory = targetFileURLs.first?.deletingLastPathComponent() else {
      logger.error("❌ [Upscale] No target path candidates for \(sourceFileURL.lastPathComponent)")
      return nil
    }

    do {
      try fileManager.createDirectory(at: targetDirectory, withIntermediateDirectories: true)
    } catch {
      logger.error("❌ [Upscale] Failed to create target directory: \(targetDirectory.path)")
      return nil
    }

    for targetFileURL in targetFileURLs {
      guard let destinationType = destinationUTType(for: targetFileURL) else {
        logger.debug(
          "⏭️ [Upscale] Unsupported destination type for \(targetFileURL.lastPathComponent), trying fallback"
        )
        continue
      }

      let stagingURL = BookStorageLayout.renderedPDFStagingURL(bookDir: targetDirectory)
      guard
        let destination = CGImageDestinationCreateWithURL(
          stagingURL as CFURL,
          destinationType.identifier as CFString,
          1,
          nil
        )
      else {
        logger.error(
          "❌ [Upscale] CGImageDestinationCreateWithURL failed: file=\(targetFileURL.lastPathComponent), type=\(destinationType.identifier)"
        )
        continue
      }

      CGImageDestinationAddImage(destination, image, nil)
      if CGImageDestinationFinalize(destination) {
        return (stagingURL, targetFileURL)
      }

      try? fileManager.removeItem(at: stagingURL)
      logger.error(
        "❌ [Upscale] CGImageDestinationFinalize failed: file=\(targetFileURL.lastPathComponent), type=\(destinationType.identifier)"
      )
    }

    return nil
  }

  private func updateAnimatedPresentation(
    knownAnimatedState: Bool?,
    sourceFileURL: URL?,
    for pageID: ReaderPageID
  ) {
    var didChange = false

    if let knownAnimatedState {
      if animatedPageStates[pageID] != knownAnimatedState {
        animatedPageStates[pageID] = knownAnimatedState
        didChange = true
      }
    } else if animatedPageStates.removeValue(forKey: pageID) != nil {
      didChange = true
    }

    if let sourceFileURL {
      if animatedPageSourceFileURLs[pageID] != sourceFileURL {
        animatedPageSourceFileURLs[pageID] = sourceFileURL
        didChange = true
      }
    } else if animatedPageSourceFileURLs.removeValue(forKey: pageID) != nil {
      didChange = true
    }

    if didChange {
      invalidatePresentation(.pages([pageID]))
    }
  }

  private func prepareAnimatedPagePlaybackURL(pageIndex: Int) async {
    guard pageIndex >= 0 && pageIndex < readerPages.count else { return }
    guard let pageID = readerPageID(forPageIndex: pageIndex) else { return }
    let page = readerPages[pageIndex].page
    guard page.isAnimatedImageCandidate else {
      updateAnimatedPresentation(knownAnimatedState: false, sourceFileURL: nil, for: pageID)
      return
    }

    guard let fileURL = await getPageImageFileURL(for: readerPages[pageIndex], priority: .visible).url
    else { return }
    let isAnimated = Self.detectAnimatedState(for: page, fileURL: fileURL)
    updateAnimatedPresentation(
      knownAnimatedState: isAnimated,
      sourceFileURL: isAnimated ? fileURL : nil,
      for: pageID
    )
  }

  private func resolvedDownloadURL(for page: BookPage, bookId: String) -> URL? {
    if let url = page.downloadURL {
      return url
    }
    return BookService.getBookPageURL(bookId: bookId, page: page.number)
  }
}

#if os(iOS) || os(tvOS)
  extension ReaderPageLoadScheduler: MemoryWarningListener {
    func handleMemoryWarning() {
      logger.warning("⚠️ [Reader/Memory] Received memory warning; pruning to visible pages only")
      pruneToVisiblePagesOnly()
    }
  }
#endif
