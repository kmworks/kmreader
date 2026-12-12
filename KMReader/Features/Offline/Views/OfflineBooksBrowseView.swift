//
// OfflineBooksBrowseView.swift
//
//

import SwiftUI

struct OfflineBooksBrowseView: View {
  let libraryIds: [String]
  let searchText: String
  let refreshTrigger: UUID
  let viewModel: BookViewModel
  @Binding var showFilterSheet: Bool
  @Binding var showSavedFilters: Bool

  @AppStorage("offlineBookBrowseOptions") private var storedBrowseOpts: BookBrowseOptions =
    Self.defaultBrowseOptions
  @AppStorage("bookBrowseLayout") private var browseLayout: BrowseLayoutMode = .grid
  @AppStorage("searchIgnoreFilters") private var searchIgnoreFilters: Bool = false

  @State private var browseOpts: BookBrowseOptions = Self.defaultBrowseOptions
  @State private var hasInitialized = false

  private static var defaultBrowseOptions: BookBrowseOptions {
    var options = BookBrowseOptions()
    options.sortField = .downloadDate
    options.sortDirection = .descending
    return options
  }

  var body: some View {
    VStack {
      BookFilterView(
        browseOpts: $browseOpts,
        showFilterSheet: $showFilterSheet,
        showSavedFilters: $showSavedFilters,
        filterType: .books,
        libraryIds: libraryIds,
        includeOfflineSorts: true,
        ignoresFiltersForSearch: ignoresFiltersForSearch,
        layoutMode: $browseLayout
      )
      .padding(.horizontal)

      BooksQueryView(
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
      await loadBooks(refresh: true)
    }
    .onChange(of: refreshTrigger) { _, _ in
      Task {
        await loadBooks(refresh: true)
      }
    }
    .onChange(of: browseOpts) { oldValue, newValue in
      if oldValue != newValue {
        storedBrowseOpts = newValue
        Task {
          await loadBooks(refresh: true)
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
        await loadBooks(refresh: true)
      }
    }
    .onReceive(NotificationCenter.default.publisher(for: .bookProjectionDidChange)) { notification in
      guard !ignoresFiltersForSearch, browseOpts.downloadFilter != .all,
        ContentProjectionNotifier.changeReasons(from: notification).contains(.downloadStatus)
      else { return }
      Task {
        await viewModel.revalidateBrowseBooks()
      }
    }
  }

  private func loadBooks(refresh: Bool) async {
    let effectiveBrowseOpts = ignoresFiltersForSearch ? browseOpts.filtersCleared : browseOpts

    await viewModel.loadBrowseBooks(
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
