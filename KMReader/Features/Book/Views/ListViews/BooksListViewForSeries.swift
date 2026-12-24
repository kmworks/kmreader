//
// BooksListViewForSeries.swift
//
//

import SwiftUI

// Books list view for series detail
struct BooksListViewForSeries: View {
  let seriesId: String
  @Bindable var bookViewModel: BookViewModel
  @Binding var showFilterSheet: Bool
  @Binding var showSavedFilters: Bool
  @Bindable var selection: BatchSelectionModel

  @AppStorage("seriesDetailLayout") private var layoutMode: BrowseLayoutMode = .list
  @AppStorage("seriesBookBrowseOptions") private var browseOpts: BookBrowseOptions =
    BookBrowseOptions()
  @AppStorage("currentAccount") private var current: Current = .init()
  @AppStorage("isOffline") private var isOffline: Bool = false

  @State private var loadedSeriesId: String?
  @State private var seriesBookIds: [String] = []

  private var selectableBookIds: [String] {
    BatchSelectionModel.candidateIds(
      members: seriesBookIds,
      loaded: bookViewModel.pagination.currentItems.map(\.id),
      isFiltered: browseOpts.hasActiveFilters(includeDownloadFilter: !current.isLocal)
    )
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
        BookFilterView(
          browseOpts: $browseOpts,
          showFilterSheet: $showFilterSheet,
          showSavedFilters: $showSavedFilters,
          filterType: .seriesBooks,
          seriesId: seriesId,
          layoutMode: $layoutMode
        )

        if supportsSelectionMode && !selection.isActive && current.capabilities.canModifyCatalog {
          Button {
            selection.enter()
          } label: {
            Image(systemName: "checkmark.circle")
          }
          .adaptiveButtonStyle(.bordered)
          .optimizedControlSize()
          .transition(.opacity.combined(with: .scale))
        }
      }
      .padding(.horizontal)

      SeriesBooksQueryView(
        seriesId: seriesId,
        bookViewModel: bookViewModel,
        browseOpts: browseOpts,
        browseLayout: layoutMode,
        isSelectionMode: supportsSelectionMode && selection.isActive,
        selectedBookIds: $selection.selectedIds
      )
    }
    .task(id: seriesId) {
      // Selection lives on the shell and survives wide-layout recreation.
      if selection.isActive {
        await loadAllSeriesBookIds()
      }
      guard loadedSeriesId != seriesId else { return }
      await refreshBooks(refresh: true)
      guard !Task.isCancelled else { return }
      loadedSeriesId = seriesId
    }
    .onChange(of: browseOpts) {
      selection.clearSelection()
      Task {
        await refreshBooks(refresh: true)
      }
    }
    .onChange(of: selectableBookIds, initial: true) { _, ids in
      selection.candidateIds = ids
    }
    .onChange(of: selection.isActive) { _, isActive in
      if isActive {
        Task {
          await loadAllSeriesBookIds()
        }
      }
    }
    .onChange(of: selection.reloadID) { _, _ in
      Task {
        let loadID = bookViewModel.pagination.loadID
        await bookViewModel.waitForActiveLoad()
        // A full refresh during the wait (e.g. a filter change) owns the list now.
        guard bookViewModel.pagination.loadID == loadID else { return }
        await loadAllSeriesBookIds()
        await bookViewModel.revalidateSeriesBooks(seriesId: seriesId, browseOpts: browseOpts)
      }
    }
  }

  private func loadAllSeriesBookIds() async {
    guard let database = try? await DatabaseOperator.database() else { return }
    seriesBookIds = await database.fetchAllSeriesBookIds(
      seriesId: seriesId,
      instanceId: current.instanceId
    )
  }

  private func refreshBooks(refresh: Bool) async {
    await bookViewModel.loadSeriesBooks(
      seriesId: seriesId,
      browseOpts: browseOpts,
      refresh: refresh
    )
  }
}
