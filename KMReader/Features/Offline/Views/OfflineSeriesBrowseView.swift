//
// OfflineSeriesBrowseView.swift
//
//

import SwiftUI

struct OfflineSeriesBrowseView: View {
  let libraryIds: [String]
  let searchText: String
  let refreshTrigger: UUID
  let viewModel: SeriesViewModel
  @Binding var showFilterSheet: Bool
  @Binding var showSavedFilters: Bool

  @AppStorage("offlineSeriesBrowseOptions") private var storedBrowseOpts: SeriesBrowseOptions =
    Self.defaultBrowseOptions
  @AppStorage("seriesBrowseLayout") private var browseLayout: BrowseLayoutMode = .grid
  @AppStorage("searchIgnoreFilters") private var searchIgnoreFilters: Bool = false

  @State private var browseOpts: SeriesBrowseOptions = Self.defaultBrowseOptions
  @State private var hasInitialized = false

  private static var defaultBrowseOptions: SeriesBrowseOptions {
    var options = SeriesBrowseOptions()
    options.sortField = .downloadDate
    options.sortDirection = .descending
    return options
  }

  var body: some View {
    VStack {
      SeriesFilterView(
        browseOpts: $browseOpts,
        showFilterSheet: $showFilterSheet,
        showSavedFilters: $showSavedFilters,
        libraryIds: libraryIds,
        includeOfflineSorts: true,
        ignoresFiltersForSearch: ignoresFiltersForSearch,
        layoutMode: $browseLayout
      )
      .padding(.horizontal)

      SeriesQueryView(
        libraryIds: libraryIds,
        searchText: searchText,
        browseOpts: ignoresFiltersForSearch ? browseOpts.filtersCleared : browseOpts,
        browseLayout: browseLayout,
        viewModel: viewModel,
        useLocalOnly: true,
        offlineOnly: true
      )
    }
    .task {
      guard !hasInitialized else { return }
      if browseOpts != storedBrowseOpts {
        browseOpts = storedBrowseOpts
        hasInitialized = true
        return
      }
      hasInitialized = true
      await loadSeries(refresh: true)
    }
    .onChange(of: refreshTrigger) { _, _ in
      Task {
        await loadSeries(refresh: true)
      }
    }
    .onChange(of: browseOpts) { oldValue, newValue in
      if oldValue != newValue {
        storedBrowseOpts = newValue
        Task {
          await loadSeries(refresh: true)
        }
      }
    }
    .onChange(of: storedBrowseOpts) { _, newValue in
      if browseOpts != newValue {
        browseOpts = newValue
      }
    }
    .onChange(of: searchText) { _, _ in
      Task {
        await loadSeries(refresh: true)
      }
    }
    .onReceive(NotificationCenter.default.publisher(for: .seriesProjectionDidChange)) { notification in
      guard !ignoresFiltersForSearch, browseOpts.downloadFilter != .all,
        ContentProjectionNotifier.changeReasons(from: notification).contains(.downloadStatus)
      else { return }
      Task {
        await viewModel.revalidateBrowseSeries()
      }
    }
  }

  private func loadSeries(refresh: Bool) async {
    let effectiveBrowseOpts = ignoresFiltersForSearch ? browseOpts.filtersCleared : browseOpts
    await viewModel.loadSeries(
      browseOpts: effectiveBrowseOpts,
      searchText: searchText,
      libraryIds: libraryIds,
      refresh: refresh,
      useLocalOnly: true,
      offlineOnly: true
    )
  }

  private var ignoresFiltersForSearch: Bool {
    searchIgnoreFilters && !searchText.isEmpty
  }

}
