//
// SmartListBooksListView.swift
//
//

import SwiftUI

struct SmartListBooksListView: View {
  let smartListId: String
  @Bindable var selection: BatchSelectionModel

  @AppStorage("smartListBookBrowseLayout") private var layoutMode: BrowseLayoutMode = .list
  @AppStorage("smartListBookBrowseOptions") private var browseOpts: BookBrowseOptions =
    BookBrowseOptions()
  @AppStorage("isOffline") private var isOffline: Bool = false

  @State private var bookViewModel = BookViewModel()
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

  private var loadedBookIds: [String] {
    bookViewModel.pagination.currentItems.map(\.id)
  }

  var body: some View {
    VStack(alignment: .leading, spacing: 8) {
      HStack(spacing: 8) {
        BookFilterView(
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
        isLoading: bookViewModel.isLoading,
        isEmpty: bookViewModel.pagination.isEmpty,
        emptyIcon: ContentIcon.book,
        emptyTitle: LocalizedStringKey("No books found"),
        emptyMessage: LocalizedStringKey("Try adjusting the filters."),
        onRetry: {
          Task { await loadBooks(refresh: true) }
        }
      ) {
        switch layoutMode {
        case .grid, .largeGrid:
          LazyVGrid(columns: columns, spacing: spacing) {
            ForEach(bookViewModel.pagination.items) { book in
              Group {
                if selection.isActive {
                  BookSelectionItemView(
                    bookId: book.id,
                    layout: layoutMode,
                    selectedBookIds: $selection.selectedIds,
                    cardWidth: layoutMode.cardWidth,
                    showSeriesTitle: true
                  )
                } else {
                  BookQueryItemView(
                    bookId: book.id,
                    layout: layoutMode,
                    showSeriesTitle: true,
                    cardWidth: layoutMode.cardWidth,
                    onItemMissing: {
                      bookViewModel.removeBook(id: book.id)
                    }
                  )
                }
              }
              .onAppear {
                if bookViewModel.pagination.shouldLoadMore(after: book) {
                  Task { await loadBooks(refresh: false) }
                }
              }
            }
          }
          .padding(.horizontal)
        case .list:
          LazyVStack {
            ForEach(bookViewModel.pagination.items) { book in
              Group {
                if selection.isActive {
                  BookSelectionItemView(
                    bookId: book.id,
                    layout: .list,
                    selectedBookIds: $selection.selectedIds,
                    showSeriesTitle: true
                  )
                } else {
                  BookQueryItemView(
                    bookId: book.id,
                    layout: .list,
                    showSeriesTitle: true,
                    onItemMissing: {
                      bookViewModel.removeBook(id: book.id)
                    }
                  )
                }
              }
              .onAppear {
                if bookViewModel.pagination.shouldLoadMore(after: book) {
                  Task { await loadBooks(refresh: false) }
                }
              }
              if !bookViewModel.pagination.isLast(book) {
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
      await loadBooks(refresh: true)
      guard !Task.isCancelled else { return }
      loadedSmartListId = smartListId
    }
    .onChange(of: browseOpts) {
      selection.clearSelection()
      Task {
        await loadBooks(refresh: true)
      }
    }
    .onReceive(NotificationCenter.default.publisher(for: .bookProjectionDidChange)) { _ in
      Task { await revalidateBooks() }
    }
    .onReceive(NotificationCenter.default.publisher(for: .smartListMembershipDidChange)) { _ in
      Task { await revalidateBooks() }
    }
    .onReceive(NotificationCenter.default.publisher(for: .smartListsDidChange)) { notification in
      guard notification.userInfo?["smartListId"] as? String == smartListId else { return }
      Task { await revalidateBooks() }
    }
    .onChange(of: loadedBookIds, initial: true) { _, ids in
      selection.candidateIds = ids
    }
    .onChange(of: selection.reloadID) { _, _ in
      Task { await revalidateBooks() }
    }
  }

  private func loadBooks(refresh: Bool) async {
    await bookViewModel.loadSmartListBooks(
      smartListId: smartListId,
      browseOpts: browseOpts,
      refresh: refresh
    )
  }

  /// The stored server-side filter may be read-status-based even when the
  /// overlay options are not, so every book change revalidates the window.
  private func revalidateBooks() async {
    await bookViewModel.revalidateSmartListBooks(
      smartListId: smartListId,
      browseOpts: browseOpts
    )
  }
}
