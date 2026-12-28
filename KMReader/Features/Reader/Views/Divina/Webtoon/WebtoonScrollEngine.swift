//
// WebtoonScrollEngine.swift
//

import Foundation

@MainActor
final class WebtoonScrollEngine {
  var currentPageID: ReaderPageID?
  var pendingReloadCurrentPageID: ReaderPageID?
  var pendingReloadPreCapturedOffset: CGFloat?
  var hasScrolledToInitialPage: Bool = false

  private(set) var contentItems: [WebtoonContentItems.Item] = []
  private(set) var itemIndexByPageID: [ReaderPageID: Int] = [:]

  private var contentItemsVersion: Int = -1
  private var initialScrollRetrier: InitialScrollRetrier
  private var initialScrollGeneration: Int = 0

  init(
    initialPageID: ReaderPageID?,
    maxInitialScrollRetries: Int = WebtoonConstants.initialScrollMaxRetries
  ) {
    currentPageID = initialPageID
    initialScrollRetrier = InitialScrollRetrier(maxRetries: maxInitialScrollRetries)
  }

  var itemCount: Int {
    contentItems.count
  }

  @discardableResult
  func rebuildContentItemsIfNeeded(viewModel: ReaderViewModel?) -> Bool {
    guard let viewModel else {
      let didChange = !contentItems.isEmpty || !itemIndexByPageID.isEmpty
      contentItems = []
      itemIndexByPageID = [:]
      contentItemsVersion = -1
      return didChange
    }

    let version = viewModel.readerPagesVersion
    guard version != contentItemsVersion else { return false }

    let snapshot = WebtoonContentItems.build(from: viewModel)
    let didChange = snapshot.items != contentItems
    contentItems = snapshot.items
    itemIndexByPageID = snapshot.itemIndexByPageID
    contentItemsVersion = version
    return didChange
  }

  func needsRebuild(viewModel: ReaderViewModel?) -> Bool {
    guard let viewModel else { return !contentItems.isEmpty }
    return viewModel.readerPagesVersion != contentItemsVersion
  }

  func itemIndex(forPageID pageID: ReaderPageID?) -> Int? {
    guard let pageID else { return nil }
    return itemIndexByPageID[pageID]
  }

  func resolvedPageID(forItemIndex itemIndex: Int, viewModel: ReaderViewModel?) -> ReaderPageID? {
    guard itemIndex >= 0, itemIndex < contentItems.count else { return nil }
    switch contentItems[itemIndex] {
    case .page(let pageID):
      return pageID
    case .end(let segmentBookId):
      return viewModel?.lastPageID(forSegmentBookId: segmentBookId)
    }
  }

  enum Update: Equatable {
    case presentation
    case tracking(ReaderNavigationAction)
    case navigation(ReaderNavigationAction)
  }

  func update(_ update: Update, at index: Int, in viewModel: ReaderViewModel?) {
    guard let viewModel, let page = resolvedPageID(forItemIndex: index, viewModel: viewModel) else { return }
    let item: ReaderViewItem
    switch contentItems[index] {
    case .page: item = .page(id: page)
    case .end: item = .end(id: page)
    }
    let anchor = ReaderPositionAnchor(item: item, focusedPageID: page)
    let previous = currentPageID ?? viewModel.currentReaderPage?.id
    currentPageID = page
    let action: ReaderNavigationAction
    switch update {
    case .tracking(let input), .navigation(let input): action = input
    case .presentation:
      viewModel.restoreCurrentPosition(anchor: anchor)
      return
    }

    if let previous, viewModel.isSegmentBook(previous.bookId, before: page.bookId),
      let last = viewModel.lastPageID(forSegmentBookId: previous.bookId)
    {
      viewModel.updateCurrentPosition(
        anchor: ReaderPositionAnchor(action: action, item: .end(id: last), focusedPageID: last))
    }
    if case .navigation = update { viewModel.updateCurrentPosition(anchor: anchor.withAction(action)) }
  }

  func resetInitialScrollRetrier() {
    initialScrollRetrier.reset()
    initialScrollGeneration &+= 1
  }

  func scheduleInitialScroll(
    currentPageID: ReaderPageID?,
    schedule: @escaping InitialScrollRetrier.DelayScheduler,
    canScrollToPageID: @escaping (ReaderPageID?) -> Bool,
    perform: @escaping (ReaderPageID?) -> Void
  ) {
    resetInitialScrollRetrier()
    requestInitialScroll(
      currentPageID,
      delay: WebtoonConstants.initialScrollDelay,
      schedule: schedule,
      canScrollToPageID: canScrollToPageID,
      perform: perform
    )
  }

  func requestInitialScroll(
    _ pageID: ReaderPageID?,
    delay: TimeInterval,
    schedule: @escaping InitialScrollRetrier.DelayScheduler,
    canScrollToPageID: @escaping (ReaderPageID?) -> Bool,
    perform: @escaping (ReaderPageID?) -> Void
  ) {
    let scheduledGeneration = initialScrollGeneration
    initialScrollRetrier.schedule(after: delay, using: schedule) { [weak self] in
      guard let self,
        scheduledGeneration == self.initialScrollGeneration,
        !self.hasScrolledToInitialPage,
        canScrollToPageID(pageID)
      else { return }
      perform(pageID)
    }
  }
}
