//
// CollectionSeriesListView.swift
//
//

import SwiftUI

// Series list view for collection
struct CollectionSeriesListView: View {
  let collectionId: String
  @Binding var showFilterSheet: Bool
  @Binding var showSavedFilters: Bool

  @AppStorage("collectionDetailLayout") private var layoutMode: BrowseLayoutMode = .list
  @AppStorage("collectionSeriesBrowseOptions") private var browseOpts: CollectionSeriesBrowseOptions =
    CollectionSeriesBrowseOptions()
  @AppStorage("currentAccount") private var current: Current = .init()
  @AppStorage("isOffline") private var isOffline: Bool = false

  @Bindable var selection: BatchSelectionModel

  @State private var seriesViewModel = SeriesViewModel()
  @State private var collectionItem: CollectionDisplayItem?
  @State private var loadedCollectionId: String?
  @State private var loadedOrdered: Bool?

  private var isOrdered: Bool {
    collectionItem?.ordered ?? true
  }

  private var selectableSeriesIds: [String] {
    // Without its membership the list hides its rows, so nothing is selectable.
    guard let collectionItem else { return [] }
    return BatchSelectionModel.candidateIds(
      members: collectionItem.seriesIds,
      loaded: seriesViewModel.pagination.currentItems.map(\.id),
      isFiltered: browseOpts.hasActiveFilters(includeDownloadFilter: !current.isLocal)
    )
  }

  init(
    collectionId: String,
    showFilterSheet: Binding<Bool>,
    showSavedFilters: Binding<Bool>,
    selection: BatchSelectionModel
  ) {
    self.collectionId = collectionId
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
        CollectionSeriesFilterView(
          browseOpts: $browseOpts,
          showFilterSheet: $showFilterSheet,
          showSavedFilters: $showSavedFilters,
          collectionId: collectionId,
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

      if collectionItem != nil {
        CollectionSeriesQueryView(
          collectionId: collectionId,
          seriesViewModel: seriesViewModel,
          browseOpts: browseOpts,
          browseLayout: layoutMode,
          ordered: isOrdered,
          isSelectionMode: supportsSelectionMode && selection.isActive,
          selectedSeriesIds: $selection.selectedIds
        )
      } else if seriesViewModel.isLoading {
        ProgressView()
          .frame(maxWidth: .infinity)
          .padding()
      }
    }
    .task(id: collectionId) {
      guard loadedCollectionId != collectionId else { return }
      await refreshSeries()
      guard !Task.isCancelled else { return }
      loadedCollectionId = collectionId
    }
    .onChange(of: browseOpts) {
      selection.clearSelection()
      Task {
        await refreshSeries()
      }
    }
    .onChange(of: selectableSeriesIds, initial: true) { _, ids in
      selection.candidateIds = ids
    }
    .onReceive(NotificationCenter.default.publisher(for: .seriesProjectionDidChange)) {
      notification in
      guard shouldRefreshForSeriesProjection(notification) else { return }
      Task { await revalidateSeriesIfNeeded(for: notification) }
    }
    .onReceive(NotificationCenter.default.publisher(for: .collectionProjectionDidChange)) {
      notification in
      guard shouldRefreshForCollectionProjection(notification) else { return }
      Task { await revalidateSeries() }
    }
    .onChange(of: selection.reloadID) { _, _ in
      seriesViewModel.removeItems(withIDs: selection.removedMemberIds)
      Task { await revalidateSeries(waitsForActiveLoad: true) }
    }
  }

  private func refreshSeries() async {
    await loadCollection()
    guard let collectionItem else { return }
    loadedOrdered = collectionItem.ordered
    await seriesViewModel.loadCollectionSeries(
      collectionId: collectionId,
      browseOpts: browseOpts,
      ordered: collectionItem.ordered,
      refresh: true
    )
  }

  private func loadCollection() async {
    guard let database = try? await DatabaseOperator.database() else {
      collectionItem = nil
      selection.memberCount = 0
      return
    }
    collectionItem = try? await database.fetchCollectionDisplayItem(
      collectionId: collectionId,
      instanceId: current.instanceId
    )
    selection.memberCount = collectionItem?.seriesIds.count ?? 0
  }

  /// Pure reading-progress changes (e.g. reader closed) are applied by the
  /// item rows themselves from GRDB; the ID list is only revalidated when the
  /// change can alter membership for the current browse options.
  private func revalidateSeriesIfNeeded(for notification: Notification) async {
    let reasons = ContentProjectionNotifier.changeReasons(from: notification)
    if reasons.isSubset(of: [.readingProgress])
      && !browseOpts.isSensitiveToReadingProgress(ordered: isOrdered)
    {
      await loadCollection()
      return
    }
    await revalidateSeries()
  }

  /// Projection-change-driven refresh: revalidates the loaded window in place
  /// so the scroll position and loaded pages are preserved. Switching between
  /// ordered and unordered reloads from the first page.
  private func revalidateSeries(waitsForActiveLoad: Bool = false) async {
    let loadID = seriesViewModel.pagination.loadID
    if waitsForActiveLoad {
      await seriesViewModel.waitForActiveLoad()
      // A full refresh during the wait (e.g. an ordering or filter change) owns the list now.
      guard seriesViewModel.pagination.loadID == loadID else { return }
    }
    await loadCollection()
    guard let collectionItem else { return }
    if loadedOrdered != collectionItem.ordered {
      await refreshSeries()
      return
    }
    await seriesViewModel.revalidateCollectionSeries(
      collectionId: collectionId,
      browseOpts: browseOpts,
      ordered: collectionItem.ordered
    )
  }

  private func shouldRefreshForCollectionProjection(_ notification: Notification) -> Bool {
    if notification.userInfo?["collectionId"] as? String == collectionId {
      return true
    }
    if let ids = notification.userInfo?["collectionIds"] as? [String], ids.contains(collectionId) {
      return true
    }
    if let ids = notification.userInfo?["collectionIds"] as? Set<String>, ids.contains(collectionId) {
      return true
    }
    return false
  }

  private func shouldRefreshForSeriesProjection(_ notification: Notification) -> Bool {
    let changedIds = changedSeriesIds(from: notification)
    guard !changedIds.isEmpty else { return true }
    guard let currentIds = collectionItem?.seriesIds else { return true }
    return !changedIds.isDisjoint(with: currentIds)
  }

  private func changedSeriesIds(from notification: Notification) -> Set<String> {
    if let ids = notification.userInfo?["seriesIds"] as? Set<String> {
      return ids
    }
    if let ids = notification.userInfo?["seriesIds"] as? [String] {
      return Set(ids)
    }
    if let id = notification.userInfo?["seriesId"] as? String {
      return [id]
    }
    return []
  }

}
