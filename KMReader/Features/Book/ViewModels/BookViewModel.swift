//
// BookViewModel.swift
//
//

import Foundation
import SwiftUI

@MainActor
@Observable
class BookViewModel {
  var currentBook: Book?
  var isLoading = false {
    didSet {
      guard !isLoading else { return }
      isRevalidating = false
      let waiters = loadWaiters
      loadWaiters.removeAll()
      waiters.forEach { $0.resume() }
    }
  }
  private(set) var totalCount: Int?
  private(set) var loadError: Error?

  private(set) var pagination: PaginationState<IdentifiedString>
  private var remoteScan = DownloadFilteredScanCursor()
  /// Browse revalidation reasons that arrived while a load was running, replayed once idle.
  private var pendingBrowseRevalidationReasons: Set<ContentProjectionChangeReason> = []
  /// The running load fetches the loaded rows again, so it won't bring the next page.
  @ObservationIgnored private var isRevalidating = false
  @ObservationIgnored private var loadWaiters: [CheckedContinuation<Void, Never>] = []

  init(pageSize: Int = 50) {
    pagination = PaginationState<IdentifiedString>(pageSize: pageSize)
  }

  private var lastBrowseQuery:
    (
      browseOpts: BookBrowseOptions,
      searchText: String,
      libraryIds: [String]?,
      useLocalOnly: Bool,
      offlineOnly: Bool
    )?

  func loadSeriesBooks(
    seriesId: String,
    browseOpts: BookBrowseOptions,
    refresh: Bool = true
  ) async {
    var browseOpts = browseOpts
    if AppConfig.current.isLocal {
      browseOpts.downloadFilter = .all
    }
    guard let loadID = await beginLoad(refresh: refresh) else { return }

    defer {
      if loadID == pagination.loadID {
        withAnimation {
          isLoading = false
        }
      }
    }

    if AppConfig.isOffline {
      guard let database = try? await DatabaseOperator.database() else {
        guard loadID == pagination.loadID else { return }
        applyPage(ids: [], moreAvailable: false)
        return
      }
      let ids = await database.fetchSeriesBookIds(
        seriesId: seriesId,
        browseOpts: browseOpts,
        page: pagination.currentPage,
        size: pagination.pageSize
      )
      guard loadID == pagination.loadID else { return }
      applyPage(ids: ids, moreAvailable: ids.count == pagination.pageSize)
    } else {
      do {
        let remoteOpts = normalizedRemoteBrowseOptions(browseOpts)
        if browseOpts.downloadFilter != .all {
          guard let database = try? await DatabaseOperator.database() else { return }
          let instanceId = AppConfig.current.instanceId
          let filter = browseOpts.downloadFilter
          let result = try await DownloadFilteredRemoteScanner.scan(
            from: remoteScan,
            excluding: Set(pagination.currentItems.map(\.id)),
            targetCount: pagination.pageSize,
            fetchPage: { page, size in
              try await SyncService.syncBooks(
                seriesId: seriesId,
                page: page,
                size: size,
                browseOpts: remoteOpts
              )
            },
            matchingIDs: { try await database.filterBookIds($0, matching: filter, instanceId: instanceId) },
            id: \.id
          )
          guard loadID == pagination.loadID else { return }
          remoteScan = result.cursor
          applyPage(ids: result.ids, moreAvailable: result.cursor.hasMore)
          return
        }
        let page = try await SyncService.syncBooks(
          seriesId: seriesId,
          page: pagination.currentPage,
          size: pagination.pageSize,
          browseOpts: remoteOpts
        )

        guard loadID == pagination.loadID else { return }
        let ids = page.content.map { $0.id }
        applyPage(ids: ids, moreAvailable: !page.last)
      } catch {
        guard loadID == pagination.loadID else { return }
        ErrorManager.shared.alert(error: error)
      }
    }
  }

  /// Re-fetches the already-loaded page window in place, preserving scroll
  /// position. Used for projection-change-driven refreshes; explicit user
  /// actions (pull-to-refresh, filter changes) still use a full refresh.
  func revalidateSeriesBooks(
    seriesId: String,
    browseOpts: BookBrowseOptions
  ) async {
    var browseOpts = browseOpts
    if AppConfig.current.isLocal {
      browseOpts.downloadFilter = .all
    }
    await revalidateWindow(
      fetchWindow: { windowSize in
        if AppConfig.isOffline {
          guard let database = try? await DatabaseOperator.database() else { return nil }
          let ids = await database.fetchSeriesBookIds(
            seriesId: seriesId,
            browseOpts: browseOpts,
            page: 0,
            size: windowSize
          )
          return (ids, ids.count == windowSize, nil)
        }
        do {
          if browseOpts.downloadFilter != .all {
            guard let database = try? await DatabaseOperator.database() else { return nil }
            let instanceId = AppConfig.current.instanceId
            let filter = browseOpts.downloadFilter
            let remoteOpts = normalizedRemoteBrowseOptions(browseOpts)
            let result = try await DownloadFilteredRemoteScanner.scan(
              coveredPages: remoteScan.nextPage,
              targetCount: windowSize,
              fetchPage: { page, size in
                try await SyncService.syncBooks(
                  seriesId: seriesId,
                  page: page,
                  size: size,
                  browseOpts: remoteOpts
                )
              },
              matchingIDs: { try await database.filterBookIds($0, matching: filter, instanceId: instanceId) },
              id: \.id
            )
            return (result.ids, result.cursor.hasMore, result.cursor)
          }
          let page = try await SyncService.syncBooks(
            seriesId: seriesId,
            page: 0,
            size: windowSize,
            browseOpts: normalizedRemoteBrowseOptions(browseOpts)
          )
          return (page.content.map { $0.id }, !page.last, nil)
        } catch {
          return nil
        }
      },
      refreshFallback: {
        await loadSeriesBooks(seriesId: seriesId, browseOpts: browseOpts, refresh: true)
      }
    )
  }

  private func applyPage(ids: [String], moreAvailable: Bool) {
    let wrappedIds = ids.map(IdentifiedString.init)
    withAnimation {
      _ = pagination.applyPage(wrappedIds)
    }
    pagination.advance(moreAvailable: moreAvailable)
  }

  func removeBook(id: String) {
    removeItems(withIDs: [id])
  }

  /// Drops rows from the loaded window without invalidating it, e.g. members
  /// just removed from a read list.
  func removeItems(withIDs ids: Set<String>) {
    guard !ids.isEmpty else { return }
    withAnimation {
      let before = pagination.items.count
      if pagination.removeItems(withIDs: ids), let count = totalCount {
        totalCount = max(0, count - (before - pagination.items.count))
      }
    }
  }

  /// Suspends while a load is running. `revalidateWindow` returns at once during
  /// a load, so a reload that must not get lost waits for it first.
  func waitForActiveLoad() async {
    while isLoading {
      await withCheckedContinuation { loadWaiters.append($0) }
    }
  }

  /// Shared windowing for revalidation: re-fetches pages 0..<currentPage as a
  /// single window and replaces the loaded items in place, keeping currentPage
  /// and loadID so scroll position and item identity survive the update.
  private func revalidateWindow(
    fetchWindow: (Int) async -> (
      ids: [String], moreAvailable: Bool, scanCursor: DownloadFilteredScanCursor?
    )?,
    refreshFallback: () async -> Void
  ) async {
    guard !isLoading else { return }
    let windowSize = pagination.currentPage * pagination.pageSize
    guard windowSize > 0 else {
      await refreshFallback()
      return
    }

    let loadID = pagination.loadID
    isRevalidating = true
    withAnimation {
      isLoading = true
    }
    defer {
      if loadID == pagination.loadID {
        withAnimation {
          isLoading = false
        }
      }
      flushPendingBrowseRevalidation()
    }

    guard let result = await fetchWindow(windowSize) else { return }
    guard loadID == pagination.loadID else { return }
    if let scanCursor = result.scanCursor {
      remoteScan = scanCursor
    } else if result.moreAvailable {
      // Komga returns at most 2,000 rows at once. The next page has to follow the
      // last row that came back, or the list would skip the rows in between.
      pagination.currentPage = result.ids.count / pagination.pageSize
    }
    let wrappedIds = result.ids.map(IdentifiedString.init)
    withAnimation {
      _ = pagination.replaceItems(wrappedIds, moreAvailable: result.moreAvailable)
    }
  }

  private func beginLoad(refresh: Bool) async -> UUID? {
    if refresh {
      totalCount = nil
      loadError = nil
      remoteScan = DownloadFilteredScanCursor()
      pendingBrowseRevalidationReasons.removeAll()
      isRevalidating = false
      withAnimation {
        pagination.reset()
        isLoading = true
      }
      return pagination.loadID
    }

    // The last rows ask for the next page only when they appear, so a request
    // during a revalidation waits for it instead of getting lost.
    let loadID = pagination.loadID
    while isRevalidating {
      await withCheckedContinuation { loadWaiters.append($0) }
    }
    guard loadID == pagination.loadID, pagination.hasMorePages, !isLoading else { return nil }
    withAnimation {
      isLoading = true
    }
    return loadID
  }

  func updatePageReadProgress(bookId: String, page: Int, completed: Bool = false) async {
    do {
      try await BookService.updatePageReadProgress(
        bookId: bookId,
        page: page,
        completed: completed
      )
    } catch {
      ErrorManager.shared.alert(error: error)
    }
  }

  func markAsRead(bookId: String) async {
    do {
      try await BookService.markAsRead(bookId: bookId)
      let updatedBook = try await SyncService.syncBook(bookId: bookId)
      _ = try? await SyncService.syncSeriesDetail(seriesId: updatedBook.seriesId)
      if currentBook?.id == bookId {
        currentBook = updatedBook
      }
      await ContentProjectionNotifier.postBookAndSeriesDidChange(
        bookId: bookId,
        seriesId: updatedBook.seriesId,
        reason: .readingProgress
      )
      await postReadStatusDashboardRefresh()
      ErrorManager.shared.notify(message: String(localized: "notification.book.markedRead"))
    } catch {
      ErrorManager.shared.alert(error: error)
    }
  }

  func markAsUnread(bookId: String) async {
    do {
      try await BookService.markAsUnread(bookId: bookId)
      let updatedBook = try await SyncService.syncBook(bookId: bookId)
      _ = try? await SyncService.syncSeriesDetail(seriesId: updatedBook.seriesId)
      if currentBook?.id == bookId {
        currentBook = updatedBook
      }
      await ContentProjectionNotifier.postBookAndSeriesDidChange(
        bookId: bookId,
        seriesId: updatedBook.seriesId,
        reason: .readingProgress
      )
      await postReadStatusDashboardRefresh()
      ErrorManager.shared.notify(message: String(localized: "notification.book.markedUnread"))
    } catch {
      ErrorManager.shared.alert(error: error)
    }
  }

  func loadBrowseBooks(
    browseOpts: BookBrowseOptions,
    searchText: String = "",
    libraryIds: [String]? = nil,
    refresh: Bool = false,
    useLocalOnly: Bool = false,
    offlineOnly: Bool = false,
    reportsErrors: Bool = true
  ) async {
    var browseOpts = browseOpts
    if AppConfig.current.isLocal {
      browseOpts.downloadFilter = .all
    }
    guard let loadID = await beginLoad(refresh: refresh) else { return }
    lastBrowseQuery = (browseOpts, searchText, libraryIds, useLocalOnly, offlineOnly)

    defer {
      if loadID == pagination.loadID {
        withAnimation {
          isLoading = false
        }
      }
      flushPendingBrowseRevalidation()
    }

    if AppConfig.isOffline || useLocalOnly {
      guard let database = try? await DatabaseOperator.database() else {
        guard loadID == pagination.loadID else { return }
        totalCount = 0
        applyPage(ids: [], moreAvailable: false)
        return
      }
      let instanceId = AppConfig.current.instanceId
      let ids = await database.fetchBrowseBookIds(
        instanceId: instanceId,
        libraryIds: libraryIds,
        searchText: searchText,
        browseOpts: browseOpts,
        offset: pagination.currentPage * pagination.pageSize,
        limit: pagination.pageSize,
        offlineOnly: offlineOnly
      )
      let count = await database.countBrowseBooks(
        instanceId: instanceId,
        libraryIds: libraryIds,
        searchText: searchText,
        browseOpts: browseOpts,
        offlineOnly: offlineOnly
      )
      guard loadID == pagination.loadID else { return }
      totalCount = count
      applyPage(ids: ids, moreAvailable: ids.count == pagination.pageSize)
    } else {
      do {
        let remoteOpts = normalizedRemoteBrowseOptions(browseOpts)
        if browseOpts.downloadFilter != .all {
          guard let database = try? await DatabaseOperator.database() else { return }
          let instanceId = AppConfig.current.instanceId
          let filter = browseOpts.downloadFilter
          // Pin one session for the whole multi-page scan so it cannot drift onto
          // another account after a switch, and stop as soon as that session ends.
          let session = InstanceSession.current
          let result = try await DownloadFilteredRemoteScanner.scan(
            from: remoteScan,
            excluding: Set(pagination.currentItems.map(\.id)),
            targetCount: pagination.pageSize,
            fetchPage: { page, size in
              try session.requireActive()
              return try await SyncService.syncBrowseBooks(
                libraryIds: libraryIds,
                page: page,
                size: size,
                searchTerm: searchText.isEmpty ? nil : searchText,
                browseOpts: remoteOpts,
                session: session
              )
            },
            matchingIDs: { try await database.filterBookIds($0, matching: filter, instanceId: instanceId) },
            id: \.id
          )
          guard loadID == pagination.loadID else { return }
          remoteScan = result.cursor
          totalCount = nil
          applyPage(ids: result.ids, moreAvailable: result.cursor.hasMore)
          return
        }
        let page = try await SyncService.syncBrowseBooks(
          libraryIds: libraryIds,
          page: pagination.currentPage,
          size: pagination.pageSize,
          searchTerm: searchText.isEmpty ? nil : searchText,
          browseOpts: remoteOpts
        )

        guard loadID == pagination.loadID else { return }
        totalCount = page.totalElements
        let ids = page.content.map { $0.id }
        applyPage(ids: ids, moreAvailable: !page.last)
      } catch {
        guard loadID == pagination.loadID else { return }
        if ErrorManager.shared.shouldShowError(error) {
          loadError = error
        }
        if reportsErrors {
          ErrorManager.shared.alert(error: error)
        }
      }
    }
  }

  private func normalizedRemoteBrowseOptions(_ browseOpts: BookBrowseOptions)
    -> BookBrowseOptions
  {
    guard browseOpts.sortField == .downloadDate else {
      return browseOpts
    }

    var fallback = browseOpts
    fallback.sortField = .dateAdded
    return fallback
  }

  /// Revalidates the loaded browse window in place when a projection change can
  /// add or remove rows: any catalog change on the device library, and download
  /// states under an active download-status filter.
  func revalidateBrowseBooks(for reasons: Set<ContentProjectionChangeReason>) async {
    guard let query = lastBrowseQuery else { return }
    let changesMembership =
      (AppConfig.current.isLocal
        ? reasons.contains(.content)
        : query.browseOpts.downloadFilter != .all && reasons.contains(.downloadStatus))
      || (reasons.contains(.readingProgress) && query.browseOpts.isSensitiveToReadingProgress)
    guard changesMembership else { return }
    // Don't drop a catalog change that lands mid-load (e.g. during load-more):
    // coalesce it and revalidate the whole loaded window once the load finishes.
    guard !isLoading else {
      pendingBrowseRevalidationReasons.formUnion(reasons)
      return
    }
    await revalidateBrowse()
  }

  /// Re-fetches the loaded window of the current browse query in place. Unlike
  /// `refreshBrowse`, a failed request leaves the rows available to batch actions.
  func revalidateBrowse() async {
    guard let query = lastBrowseQuery else { return }
    await revalidateWindow(
      fetchWindow: { windowSize in
        if AppConfig.isOffline || query.useLocalOnly {
          guard let database = try? await DatabaseOperator.database() else { return nil }
          let instanceId = AppConfig.current.instanceId
          let ids = await database.fetchBrowseBookIds(
            instanceId: instanceId,
            libraryIds: query.libraryIds,
            searchText: query.searchText,
            browseOpts: query.browseOpts,
            offset: 0,
            limit: windowSize,
            offlineOnly: query.offlineOnly
          )
          return (ids, ids.count == windowSize, nil)
        }
        do {
          let remoteOpts = normalizedRemoteBrowseOptions(query.browseOpts)
          let libraryIds = query.libraryIds
          let searchTerm = query.searchText.isEmpty ? nil : query.searchText
          if query.browseOpts.downloadFilter != .all {
            guard let database = try? await DatabaseOperator.database() else { return nil }
            let instanceId = AppConfig.current.instanceId
            let filter = query.browseOpts.downloadFilter
            let session = InstanceSession.current
            let result = try await DownloadFilteredRemoteScanner.scan(
              coveredPages: remoteScan.nextPage,
              targetCount: windowSize,
              fetchPage: { page, size in
                try session.requireActive()
                return try await SyncService.syncBrowseBooks(
                  libraryIds: libraryIds,
                  page: page,
                  size: size,
                  searchTerm: searchTerm,
                  browseOpts: remoteOpts,
                  session: session
                )
              },
              matchingIDs: { try await database.filterBookIds($0, matching: filter, instanceId: instanceId) },
              id: \.id
            )
            return (result.ids, result.cursor.hasMore, result.cursor)
          }
          let page = try await SyncService.syncBrowseBooks(
            libraryIds: libraryIds,
            page: 0,
            size: windowSize,
            searchTerm: searchTerm,
            browseOpts: remoteOpts
          )
          return (page.content.map { $0.id }, !page.last, nil)
        } catch {
          return nil
        }
      },
      refreshFallback: { await refreshBrowse() }
    )
  }

  /// Replays browse revalidation requests that arrived while a load was running.
  private func flushPendingBrowseRevalidation() {
    guard !isLoading, !pendingBrowseRevalidationReasons.isEmpty else { return }
    let reasons = pendingBrowseRevalidationReasons
    pendingBrowseRevalidationReasons.removeAll()
    Task {
      await revalidateBrowseBooks(for: reasons)
    }
  }

  /// Re-runs the current browse query from the first page. No-op before the
  /// first load; lets pull-to-refresh await the reload without knowing the
  /// query owned by the presenting view.
  func refreshBrowse() async {
    guard let query = lastBrowseQuery else { return }
    await loadBrowseBooks(
      browseOpts: query.browseOpts,
      searchText: query.searchText,
      libraryIds: query.libraryIds,
      refresh: true,
      useLocalOnly: query.useLocalOnly,
      offlineOnly: query.offlineOnly
    )
  }

  private func postReadStatusDashboardRefresh() async {
    await DashboardSectionRefreshNotifier.postReadStatusChanged(
      source: .manual,
      reason: "Book read status changed"
    )
  }

  func loadReadListBooks(
    readListId: String,
    browseOpts: ReadListBookBrowseOptions,
    libraryIds: [String]? = nil,
    ordered: Bool = true,
    refresh: Bool = false
  ) async {
    var browseOpts = browseOpts
    if AppConfig.current.isLocal {
      browseOpts.downloadFilter = .all
    }
    guard let loadID = await beginLoad(refresh: refresh) else { return }

    defer {
      if loadID == pagination.loadID {
        withAnimation {
          isLoading = false
        }
      }
    }

    if AppConfig.isOffline {
      guard let database = try? await DatabaseOperator.database() else {
        guard loadID == pagination.loadID else { return }
        applyPage(ids: [], moreAvailable: false)
        return
      }
      let ids = await database.fetchReadListBookIds(
        readListId: readListId,
        browseOpts: browseOpts,
        page: pagination.currentPage,
        size: pagination.pageSize
      )
      guard loadID == pagination.loadID else { return }
      applyPage(ids: ids, moreAvailable: ids.count == pagination.pageSize)
    } else {
      do {
        if browseOpts.downloadFilter != .all {
          guard let database = try? await DatabaseOperator.database() else { return }
          let instanceId = AppConfig.current.instanceId
          let filter = browseOpts.downloadFilter
          let result = try await DownloadFilteredRemoteScanner.scan(
            from: remoteScan,
            excluding: Set(pagination.currentItems.map(\.id)),
            targetCount: pagination.pageSize,
            fetchPage: { page, size in
              try await SyncService.syncReadListBooks(
                readListId: readListId,
                page: page,
                size: size,
                browseOpts: browseOpts,
                libraryIds: libraryIds,
                ordered: ordered
              )
            },
            matchingIDs: { try await database.filterBookIds($0, matching: filter, instanceId: instanceId) },
            id: \.id
          )
          guard loadID == pagination.loadID else { return }
          remoteScan = result.cursor
          applyPage(ids: result.ids, moreAvailable: result.cursor.hasMore)
          return
        }
        let page = try await SyncService.syncReadListBooks(
          readListId: readListId,
          page: pagination.currentPage,
          size: pagination.pageSize,
          browseOpts: browseOpts,
          libraryIds: libraryIds,
          ordered: ordered
        )

        guard loadID == pagination.loadID else { return }
        let ids = page.content.map { $0.id }
        applyPage(ids: ids, moreAvailable: !page.last)
      } catch {
        guard loadID == pagination.loadID else { return }
        ErrorManager.shared.alert(error: error)
      }
    }
  }

  /// Re-fetches the already-loaded page window in place, preserving scroll
  /// position. See `revalidateSeriesBooks`.
  func revalidateReadListBooks(
    readListId: String,
    browseOpts: ReadListBookBrowseOptions,
    libraryIds: [String]? = nil,
    ordered: Bool = true
  ) async {
    var browseOpts = browseOpts
    if AppConfig.current.isLocal {
      browseOpts.downloadFilter = .all
    }
    await revalidateWindow(
      fetchWindow: { windowSize in
        if AppConfig.isOffline {
          guard let database = try? await DatabaseOperator.database() else { return nil }
          let ids = await database.fetchReadListBookIds(
            readListId: readListId,
            browseOpts: browseOpts,
            page: 0,
            size: windowSize
          )
          return (ids, ids.count == windowSize, nil)
        }
        do {
          if browseOpts.downloadFilter != .all {
            guard let database = try? await DatabaseOperator.database() else { return nil }
            let instanceId = AppConfig.current.instanceId
            let filter = browseOpts.downloadFilter
            let result = try await DownloadFilteredRemoteScanner.scan(
              coveredPages: remoteScan.nextPage,
              targetCount: windowSize,
              fetchPage: { page, size in
                try await SyncService.syncReadListBooks(
                  readListId: readListId,
                  page: page,
                  size: size,
                  browseOpts: browseOpts,
                  libraryIds: libraryIds,
                  ordered: ordered
                )
              },
              matchingIDs: { try await database.filterBookIds($0, matching: filter, instanceId: instanceId) },
              id: \.id
            )
            return (result.ids, result.cursor.hasMore, result.cursor)
          }
          let page = try await SyncService.syncReadListBooks(
            readListId: readListId,
            page: 0,
            size: windowSize,
            browseOpts: browseOpts,
            libraryIds: libraryIds,
            ordered: ordered
          )
          return (page.content.map { $0.id }, !page.last, nil)
        } catch {
          return nil
        }
      },
      refreshFallback: {
        await loadReadListBooks(
          readListId: readListId,
          browseOpts: browseOpts,
          libraryIds: libraryIds,
          ordered: ordered,
          refresh: true
        )
      }
    )
  }

  func loadSmartListBooks(
    smartListId: String,
    browseOpts: BookBrowseOptions,
    refresh: Bool = false
  ) async {
    guard let loadID = await beginLoad(refresh: refresh) else { return }

    defer {
      if loadID == pagination.loadID {
        withAnimation {
          isLoading = false
        }
      }
    }

    // Smart lists are evaluated server-side; offline there is nothing to show.
    if AppConfig.isOffline {
      guard loadID == pagination.loadID else { return }
      applyPage(ids: [], moreAvailable: false)
      return
    }

    do {
      let remoteOpts = normalizedRemoteBrowseOptions(browseOpts)
      let search = BookSearch(
        condition: BookSearch.buildCondition(filters: remoteOpts.toSearchFilters()))
      if browseOpts.downloadFilter != .all {
        guard let database = try? await DatabaseOperator.database() else { return }
        let instanceId = AppConfig.current.instanceId
        let filter = browseOpts.downloadFilter
        let sort = remoteOpts.sortQueryValues
        let result = try await DownloadFilteredRemoteScanner.scan(
          from: remoteScan,
          excluding: Set(pagination.currentItems.map(\.id)),
          targetCount: pagination.pageSize,
          fetchPage: { page, size in
            try await SyncService.syncSmartListBooks(
              smartListId: smartListId,
              page: page,
              size: size,
              search: search,
              sort: sort
            )
          },
          matchingIDs: { try await database.filterBookIds($0, matching: filter, instanceId: instanceId) },
          id: \.id
        )
        guard loadID == pagination.loadID else { return }
        remoteScan = result.cursor
        applyPage(ids: result.ids, moreAvailable: result.cursor.hasMore)
        return
      }
      let page = try await SyncService.syncSmartListBooks(
        smartListId: smartListId,
        page: pagination.currentPage,
        size: pagination.pageSize,
        search: search,
        sort: remoteOpts.sortQueryValues
      )

      guard loadID == pagination.loadID else { return }
      let ids = page.content.map { $0.id }
      applyPage(ids: ids, moreAvailable: !page.last)
    } catch {
      guard loadID == pagination.loadID else { return }
      ErrorManager.shared.alert(error: error)
    }
  }

  /// Re-fetches the already-loaded page window in place, preserving scroll
  /// position. See `revalidateSeriesBooks`.
  func revalidateSmartListBooks(
    smartListId: String,
    browseOpts: BookBrowseOptions
  ) async {
    await revalidateWindow(
      fetchWindow: { windowSize in
        guard !AppConfig.isOffline else { return nil }
        do {
          let remoteOpts = normalizedRemoteBrowseOptions(browseOpts)
          let search = BookSearch(
            condition: BookSearch.buildCondition(filters: remoteOpts.toSearchFilters()))
          if browseOpts.downloadFilter != .all {
            guard let database = try? await DatabaseOperator.database() else { return nil }
            let instanceId = AppConfig.current.instanceId
            let filter = browseOpts.downloadFilter
            let sort = remoteOpts.sortQueryValues
            let result = try await DownloadFilteredRemoteScanner.scan(
              coveredPages: remoteScan.nextPage,
              targetCount: windowSize,
              fetchPage: { page, size in
                try await SyncService.syncSmartListBooks(
                  smartListId: smartListId,
                  page: page,
                  size: size,
                  search: search,
                  sort: sort
                )
              },
              matchingIDs: { try await database.filterBookIds($0, matching: filter, instanceId: instanceId) },
              id: \.id
            )
            return (result.ids, result.cursor.hasMore, result.cursor)
          }
          let page = try await SyncService.syncSmartListBooks(
            smartListId: smartListId,
            page: 0,
            size: windowSize,
            search: search,
            sort: remoteOpts.sortQueryValues
          )
          return (page.content.map { $0.id }, !page.last, nil)
        } catch {
          return nil
        }
      },
      refreshFallback: {
        await loadSmartListBooks(smartListId: smartListId, browseOpts: browseOpts, refresh: true)
      }
    )
  }
}
