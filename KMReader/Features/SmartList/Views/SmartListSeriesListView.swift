//
// SmartListSeriesListView.swift
//
//

import SwiftUI

struct SmartListSeriesListView: View {
  let smartListId: String
  @Bindable var selection: BatchSelectionModel

  @AppStorage("smartListSeriesBrowseLayout") private var layoutMode: BrowseLayoutMode = .list
  @AppStorage("smartListSeriesBrowseOptions") private var browseOpts: SeriesBrowseOptions =
    SeriesBrowseOptions()
  @AppStorage("isOffline") private var isOffline: Bool = false

  @State private var seriesViewModel = SeriesViewModel()
  @State private var showFilterSheet = false
  @State private var loadedSmartListId: String?

  private var columns: [GridItem] {
    LayoutConfig.adaptiveColumns(cardWidth: layoutMode.cardWidth)
  }

  private var spacing: CGFloat {
    LayoutConfig.defaultSpacing
  }

  private var supportsSelectionMode: Bool {
    #if os(tvOS)
      return false
    #else
      return true
    #endif
  }

  private var loadedSeriesIds: [String] {
    seriesViewModel.pagination.currentItems.map(\.id)
  }

  var body: some View {
    VStack(alignment: .leading, spacing: 8) {
      HStack(spacing: 8) {
        SeriesFilterView(
          browseOpts: $browseOpts,
          showFilterSheet: $showFilterSheet,
          showSavedFilters: .constant(false),
          showsPresets: false,
          layoutMode: $layoutMode
        )

        if supportsSelectionMode && !selection.isActive && !isOffline {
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

      BrowseStateView(
        isLoading: seriesViewModel.isLoading,
        isEmpty: seriesViewModel.pagination.isEmpty,
        emptyIcon: ContentIcon.series,
        emptyTitle: LocalizedStringKey("No series found"),
        emptyMessage: LocalizedStringKey("Try adjusting the filters."),
        onRetry: {
          Task { await loadSeries(refresh: true) }
        }
      ) {
        switch layoutMode {
        case .grid, .largeGrid:
          LazyVGrid(columns: columns, spacing: spacing) {
            ForEach(seriesViewModel.pagination.items) { series in
              Group {
                if selection.isActive {
                  SeriesSelectionItemView(
                    seriesId: series.id,
                    layout: layoutMode,
                    selectedSeriesIds: $selection.selectedIds,
                    cardWidth: layoutMode.cardWidth
                  )
                } else {
                  SeriesQueryItemView(
                    seriesId: series.id,
                    layout: layoutMode,
                    cardWidth: layoutMode.cardWidth,
                    onItemMissing: {
                      seriesViewModel.removeSeries(id: series.id)
                    }
                  )
                }
              }
              .onAppear {
                if seriesViewModel.pagination.shouldLoadMore(after: series) {
                  Task { await loadSeries(refresh: false) }
                }
              }
            }
          }
          .padding(.horizontal)
        case .list:
          LazyVStack {
            ForEach(seriesViewModel.pagination.items) { series in
              Group {
                if selection.isActive {
                  SeriesSelectionItemView(
                    seriesId: series.id,
                    layout: .list,
                    selectedSeriesIds: $selection.selectedIds
                  )
                } else {
                  SeriesQueryItemView(
                    seriesId: series.id,
                    layout: .list,
                    onItemMissing: {
                      seriesViewModel.removeSeries(id: series.id)
                    }
                  )
                }
              }
              .onAppear {
                if seriesViewModel.pagination.shouldLoadMore(after: series) {
                  Task { await loadSeries(refresh: false) }
                }
              }
              if !seriesViewModel.pagination.isLast(series) {
                Divider()
              }
            }
          }
          .padding(.horizontal)
        }
      }
    }
    .task(id: smartListId) {
      guard loadedSmartListId != smartListId else { return }
      await loadSeries(refresh: true)
      guard !Task.isCancelled else { return }
      loadedSmartListId = smartListId
    }
    .onChange(of: browseOpts) {
      selection.clearSelection()
      Task {
        await loadSeries(refresh: true)
      }
    }
    .onReceive(NotificationCenter.default.publisher(for: .seriesProjectionDidChange)) { _ in
      Task { await revalidateSeries() }
    }
    .onReceive(NotificationCenter.default.publisher(for: .smartListMembershipDidChange)) { _ in
      Task { await revalidateSeries() }
    }
    .onReceive(NotificationCenter.default.publisher(for: .smartListsDidChange)) { notification in
      guard notification.userInfo?["smartListId"] as? String == smartListId else { return }
      Task { await revalidateSeries() }
    }
    .onChange(of: loadedSeriesIds, initial: true) { _, ids in
      selection.candidateIds = ids
    }
    .onChange(of: selection.reloadID) { _, _ in
      Task { await revalidateSeries() }
    }
  }

  private func loadSeries(refresh: Bool) async {
    await seriesViewModel.loadSmartListSeries(
      smartListId: smartListId,
      browseOpts: browseOpts,
      refresh: refresh
    )
  }

  /// The stored server-side filter may be read-status-based even when the
  /// overlay options are not, so every series change revalidates the window.
  private func revalidateSeries() async {
    await seriesViewModel.revalidateSmartListSeries(
      smartListId: smartListId,
      browseOpts: browseOpts
    )
  }
}
