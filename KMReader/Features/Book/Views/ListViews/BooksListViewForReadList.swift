//
// BooksListViewForReadList.swift
//
//

import SwiftUI

// Books list view for read list
struct BooksListViewForReadList: View {
  let readListId: String
  @Binding var showFilterSheet: Bool
  @Binding var showSavedFilters: Bool

  @AppStorage("readListDetailLayout") private var layoutMode: BrowseLayoutMode = .list
  @AppStorage("readListBookBrowseOptions") private var browseOpts: ReadListBookBrowseOptions =
    ReadListBookBrowseOptions()
  @AppStorage("currentAccount") private var current: Current = .init()
  @AppStorage("isOffline") private var isOffline: Bool = false

  @Bindable var selection: BatchSelectionModel

  @State private var bookViewModel = BookViewModel()
  @State private var readListItem: ReadListDisplayItem?
  @State private var loadedReadListId: String?
  @State private var loadedOrdered: Bool?

  private var isOrdered: Bool {
    readListItem?.ordered ?? true
  }

  private var selectableBookIds: [String] {
    // Without its membership the list hides its rows, so nothing is selectable.
    guard let readListItem else { return [] }
    return BatchSelectionModel.candidateIds(
      members: readListItem.bookIds,
      loaded: bookViewModel.pagination.currentItems.map(\.id),
      isFiltered: browseOpts.hasActiveFilters(includeDownloadFilter: !current.isLocal)
    )
  }

  private var readListContext: ReaderReadListContext? {
    guard let readListItem else { return nil }
    return ReaderReadListContext(id: readListItem.readListId, name: readListItem.name)
  }

  init(
    readListId: String,
    showFilterSheet: Binding<Bool>,
    showSavedFilters: Binding<Bool>,
    selection: BatchSelectionModel
  ) {
    self.readListId = readListId
    self._showFilterSheet = showFilterSheet
    self._showSavedFilters = showSavedFilters
    self.selection = selection
  }

  private var supportsSelectionMode: Bool {
    #if os(tvOS)
      return false
    #else
      return true
    #endif
  }

  var body: some View {
    VStack(alignment: .leading, spacing: 8) {
      HStack(spacing: 8) {
        ReadListBookFilterView(
          browseOpts: $browseOpts,
          showFilterSheet: $showFilterSheet,
          showSavedFilters: $showSavedFilters,
          readListId: readListId,
          layoutMode: $layoutMode,
          ordered: isOrdered
        )

        if supportsSelectionMode && !selection.isActive {
          if current.capabilities.canModifyCatalog {
            Button {
              selection.enter(.actions)
            } label: {
              Image(systemName: "checkmark.circle")
            }
            .adaptiveButtonStyle(.bordered)
            .optimizedControlSize()
            .transition(.opacity.combined(with: .scale))
          }

          if current.capabilities.canEditLists {
            Button {
              selection.enter(.membership)
            } label: {
              Image(systemName: "minus.circle")
            }
            .adaptiveButtonStyle(.bordered)
            .optimizedControlSize()
            .accessibilityLabel(String(localized: "Edit Members"))
            .transition(.opacity.combined(with: .scale))
          }
        }
      }
      .padding(.horizontal)

      if readListItem != nil {
        ReadListBooksQueryView(
          readListId: readListId,
          readListContext: readListContext,
          bookViewModel: bookViewModel,
          browseOpts: browseOpts,
          browseLayout: layoutMode,
          ordered: isOrdered,
          isSelectionMode: supportsSelectionMode && selection.isActive,
          selectedBookIds: $selection.selectedIds
        )
      } else if bookViewModel.isLoading {
        ProgressView()
          .frame(maxWidth: .infinity)
          .padding()
      }
    }
    .task(id: readListId) {
      guard loadedReadListId != readListId else { return }
      await refreshBooks()
      guard !Task.isCancelled else { return }
      loadedReadListId = readListId
    }
    .onChange(of: browseOpts) {
      selection.clearSelection()
      Task {
        await refreshBooks()
      }
    }
    .onChange(of: selectableBookIds, initial: true) { _, ids in
      selection.candidateIds = ids
    }
    .onReceive(NotificationCenter.default.publisher(for: .bookProjectionDidChange)) {
      notification in
      guard shouldRefreshForBookProjection(notification) else { return }
      Task { await revalidateBooksIfNeeded(for: notification) }
    }
    .onReceive(NotificationCenter.default.publisher(for: .readListProjectionDidChange)) {
      notification in
      guard shouldRefreshForReadListProjection(notification) else { return }
      Task { await revalidateBooks() }
    }
    .onChange(of: selection.reloadID) { _, _ in
      bookViewModel.removeItems(withIDs: selection.removedMemberIds)
      Task { await revalidateBooks(waitsForActiveLoad: true) }
    }
  }

  private func refreshBooks() async {
    await loadReadList()
    guard let readListItem else { return }
    loadedOrdered = readListItem.ordered
    await bookViewModel.loadReadListBooks(
      readListId: readListId,
      browseOpts: browseOpts,
      ordered: readListItem.ordered,
      refresh: true
    )
  }

  private func loadReadList() async {
    guard let database = try? await DatabaseOperator.database() else {
      readListItem = nil
      selection.memberCount = 0
      return
    }
    readListItem = try? await database.fetchReadListDisplayItem(
      readListId: readListId,
      instanceId: current.instanceId
    )
    selection.memberCount = readListItem?.bookIds.count ?? 0
  }

  /// Pure reading-progress changes (e.g. reader closed) are applied by the
  /// item rows themselves from GRDB; the ID list is only revalidated when the
  /// change can alter membership for the current browse options.
  private func revalidateBooksIfNeeded(for notification: Notification) async {
    let reasons = ContentProjectionNotifier.changeReasons(from: notification)
    if reasons.isSubset(of: [.readingProgress])
      && !browseOpts.isSensitiveToReadingProgress(ordered: isOrdered)
    {
      await loadReadList()
      return
    }
    await revalidateBooks()
  }

  /// Projection-change-driven refresh: revalidates the loaded window in place
  /// so the scroll position and loaded pages are preserved. Switching between
  /// ordered and unordered reloads from the first page.
  private func revalidateBooks(waitsForActiveLoad: Bool = false) async {
    let loadID = bookViewModel.pagination.loadID
    if waitsForActiveLoad {
      await bookViewModel.waitForActiveLoad()
      // A full refresh during the wait (e.g. an ordering or filter change) owns the list now.
      guard bookViewModel.pagination.loadID == loadID else { return }
    }
    await loadReadList()
    guard let readListItem else { return }
    if loadedOrdered != readListItem.ordered {
      await refreshBooks()
      return
    }
    await bookViewModel.revalidateReadListBooks(
      readListId: readListId,
      browseOpts: browseOpts,
      ordered: readListItem.ordered
    )
  }

  private func shouldRefreshForReadListProjection(_ notification: Notification) -> Bool {
    if notification.userInfo?["readListId"] as? String == readListId {
      return true
    }
    if let ids = notification.userInfo?["readListIds"] as? [String], ids.contains(readListId) {
      return true
    }
    if let ids = notification.userInfo?["readListIds"] as? Set<String>, ids.contains(readListId) {
      return true
    }
    return false
  }

  private func shouldRefreshForBookProjection(_ notification: Notification) -> Bool {
    let changedIds = changedBookIds(from: notification)
    guard !changedIds.isEmpty else { return true }
    guard let currentIds = readListItem?.bookIds else { return true }
    return !changedIds.isDisjoint(with: currentIds)
  }

  private func changedBookIds(from notification: Notification) -> Set<String> {
    if let ids = notification.userInfo?["bookIds"] as? Set<String> {
      return ids
    }
    if let ids = notification.userInfo?["bookIds"] as? [String] {
      return Set(ids)
    }
    if let id = notification.userInfo?["bookId"] as? String {
      return [id]
    }
    return []
  }

}
