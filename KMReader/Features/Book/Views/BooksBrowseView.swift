//
// BooksBrowseView.swift
//
//

import SwiftUI

struct BooksBrowseView: View {
  let libraryIds: [String]
  let searchText: String
  let refreshTrigger: UUID
  let metadataFilter: MetadataFilterConfig?
  @Binding var showFilterSheet: Bool
  @Binding var showSavedFilters: Bool
  @Bindable var selection: BatchSelectionModel
  let authViewModel: AuthViewModel

  @AppStorage("bookBrowseOptions") private var storedBrowseOpts: BookBrowseOptions = BookBrowseOptions()
  @State private var browseOpts: BookBrowseOptions = BookBrowseOptions()
  @AppStorage("bookBrowseLayout") private var browseLayout: BrowseLayoutMode = .grid
  @AppStorage("searchIgnoreFilters") private var searchIgnoreFilters: Bool = false
  @AppStorage("isOffline") private var isOffline: Bool = false
  @AppStorage("currentAccount") private var current: Current = .init()

  @State private var viewModel = BookViewModel()
  @State private var initializedKey: String?

  private var supportsSelectionMode: Bool {
    #if os(tvOS)
      return false
    #else
      return true
    #endif
  }

  /// kmweb parity: Select All covers the currently loaded page window.
  private var loadedBookIds: [String] {
    viewModel.pagination.currentItems.map(\.id)
  }

  var body: some View {
    VStack {
      HStack(spacing: 8) {
        BookFilterView(
          browseOpts: $browseOpts,
          showFilterSheet: $showFilterSheet,
          showSavedFilters: $showSavedFilters,
          filterType: .books,
          libraryIds: libraryIds,
          usesRelevanceSort: usesRelevanceSort,
          ignoresFiltersForSearch: ignoresFiltersForSearch,
          layoutMode: $browseLayout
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

      BooksQueryView(
        libraryIds: libraryIds,
        searchText: searchText,
        browseOpts: effectiveBrowseOpts,
        browseLayout: browseLayout,
        viewModel: viewModel,
        selectedBookIds: supportsSelectionMode && selection.isActive ? $selection.selectedIds : nil
      )
      .task(id: initializationKey) {
        guard authViewModel.hasSettledInstance, initializedKey != initializationKey else { return }

        // Replaced scopes must not keep acting on items hidden by the new query.
        selection.clearSelection()
        if let metadataFilter = metadataFilter {
          var opts = BookBrowseOptions()
          opts.metadataFilter = metadataFilter
          browseOpts = opts
        } else {
          browseOpts = storedBrowseOpts
        }
        initializedKey = initializationKey
        // Not awaited: leaving the page cancels `.task`.
        Task {
          await loadBooks(refresh: true)
        }
      }
      .onChange(of: loadedBookIds, initial: true) { _, ids in
        selection.candidateIds = ids
      }
      .onChange(of: selection.reloadID) { _, _ in
        Task {
          let loadID = viewModel.pagination.loadID
          await viewModel.waitForActiveLoad()
          guard viewModel.pagination.loadID == loadID else { return }
          await viewModel.revalidateBrowse()
        }
      }
      .onChange(of: refreshTrigger) { _, _ in
        selection.clearSelection()
        Task {
          await loadBooks(refresh: true)
        }
      }
      .onChange(of: browseOpts) { oldValue, newValue in
        if oldValue != newValue {
          selection.clearSelection()
          if metadataFilter == nil {
            storedBrowseOpts = newValue
          }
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
        selection.clearSelection()
        Task {
          await loadBooks(refresh: true)
        }
      }
      .onReceive(NotificationCenter.default.publisher(for: .bookProjectionDidChange)) { notification in
        let reasons = ContentProjectionNotifier.changeReasons(from: notification)
        Task {
          await viewModel.revalidateBrowseBooks(for: reasons)
        }
      }
    }
  }

  private var effectiveBrowseOpts: BookBrowseOptions {
    ignoresFiltersForSearch ? browseOpts.filtersCleared : browseOpts
  }

  private var usesRelevanceSort: Bool {
    !isOffline && !searchText.isEmpty
  }

  private var ignoresFiltersForSearch: Bool {
    searchIgnoreFilters && !searchText.isEmpty
  }

  private var initializationKey: String {
    [
      libraryIds.joined(separator: ","),
      metadataFilter?.rawValue ?? "",
    ].joined(separator: "|")
  }

  private func loadBooks(refresh: Bool) async {
    await viewModel.loadBrowseBooks(
      browseOpts: effectiveBrowseOpts,
      searchText: searchText,
      libraryIds: libraryIds,
      refresh: refresh
    )
  }
}
