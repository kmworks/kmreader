//
// CollectionDetailView.swift
//
//

import SwiftUI

struct CollectionDetailView: View {
  let collectionId: String

  @AppStorage("currentAccount") private var current: Current = .init()

  @Environment(\.dismiss) private var dismiss
  @Environment(\.horizontalSizeClass) private var horizontalSizeClass

  @State private var item: CollectionDisplayItem?
  @State private var downloadStatus: SeriesDownloadStatus = .notDownloaded
  @State private var loadedCollectionId: String?
  @State private var hasError = false
  @State private var seriesSelection = BatchSelectionModel()
  @State private var showDeleteConfirmation = false
  @State private var showEditSheet = false
  @State private var showReorderSheet = false
  @State private var showFilterSheet = false
  @State private var showSavedFilters = false
  /// Measured detail-column width driving the single/two-column layout switch.
  /// Defaults wide where the wide layout can engage (iPad, macOS) so the first
  /// frame doesn't flash the single column.
  #if os(macOS)
    @State private var detailContentWidth: CGFloat = .infinity
  #else
    @State private var detailContentWidth: CGFloat = PlatformHelper.isPad ? .infinity : 0
  #endif

  init(collectionId: String) {
    self.collectionId = collectionId
  }

  /// The two-column layout engages only while the detail column is wide
  /// enough for it. iPad additionally requires regular width; macOS decides
  /// by window width alone.
  private var usesWideLayout: Bool {
    #if os(iOS)
      return PlatformHelper.isPad && horizontalSizeClass == .regular
        && detailContentWidth >= LayoutConfig.detailWideLayoutMinimumWidth
    #elseif os(macOS)
      return detailContentWidth >= LayoutConfig.detailWideLayoutMinimumWidth
    #else
      return false
    #endif
  }

  private var collection: SeriesCollection? {
    item?.collection
  }

  private var navigationTitle: String {
    collection?.name ?? String(localized: "title.collection")
  }

  private var isPinned: Bool {
    item?.isPinned ?? false
  }

  private var canReorder: Bool {
    (collection?.ordered ?? false) && (item?.seriesIds.count ?? 0) > 1
  }

  var body: some View {
    Group {
      if usesWideLayout {
        if let collection = collection {
          CollectionDetailWideLayoutView(
            collection: collection,
            item: item,
            collectionId: collectionId,
            availableWidth: detailContentWidth,
            downloadStatus: downloadStatus,
            onDownloadMutationCompleted: reloadAfterDownloadMutation,
            showFilterSheet: $showFilterSheet,
            showSavedFilters: $showSavedFilters,
            selection: seriesSelection
          )
        } else if hasError {
          collectionLoadFailureView
        } else {
          ProgressView()
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
      } else {
        ScrollView {
          VStack(alignment: .leading) {
            if let collection = collection {

              #if os(tvOS)
                collectionToolbarContent
                  .padding(.vertical, 8)
              #endif

              CollectionDetailContentView(
                collection: collection,
                downloadStatus: downloadStatus,
                onDownloadMutationCompleted: reloadAfterDownloadMutation
              ).padding(.horizontal)

              // Series list
              if item != nil {
                CollectionSeriesListView(
                  collectionId: collectionId,
                  showFilterSheet: $showFilterSheet,
                  showSavedFilters: $showSavedFilters,
                  selection: seriesSelection
                )
              }
            } else if hasError {
              collectionLoadFailureView
            } else {
              ProgressView()
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
          }
          .padding(.vertical)
        }
      }
    }
    .safeAreaInset(edge: .bottom, spacing: 0) {
      if seriesSelection.isActive {
        BatchSelectionBar(
          selection: seriesSelection,
          target: .collectionSeries(collectionId: collectionId)
        )
      }
    }
    .batchSelectionSheets(seriesSelection, target: .collectionSeries(collectionId: collectionId))
    .onGeometryChange(for: CGFloat.self, of: { $0.size.width }) {
      detailContentWidth = $0
    }
    .platformNavigationTitle(navigationTitle)
    .komgaHandoff(
      title: navigationTitle,
      url: KomgaWebLinkBuilder.collection(serverURL: current.serverURL, collectionId: collectionId),
      scope: .browse
    )
    .alert("Delete Collection?", isPresented: $showDeleteConfirmation) {
      Button("Delete", role: .destructive) {
        Task {
          await deleteCollection()
        }
      }
      Button("Cancel", role: .cancel) {}
    } message: {
      if current.isLocal {
        Text(
          "This will delete \(collection?.name ?? "this collection") from KMReader. Series and books are not deleted."
        )
      } else {
        Text("This will permanently delete \(collection?.name ?? "this collection") from Komga.")
      }
    }
    #if os(iOS) || os(macOS)
      .toolbar {
        ToolbarItem(placement: .automatic) {
          collectionToolbarContent
        }
      }
    #endif
    .sheet(isPresented: $showEditSheet) {
      if let collection = collection {
        CollectionEditSheet(collection: collection)
          .onDisappear {
            Task {
              await loadCollectionDetails()
            }
          }
      }
    }
    #if os(iOS) || os(macOS)
      .sheet(isPresented: $showReorderSheet) {
        CollectionReorderSheet(
          collectionId: collectionId,
          initialSeriesIds: item?.seriesIds ?? []
        )
      }
    #endif
    .sheet(isPresented: $showSavedFilters) {
      SavedFiltersView(filterType: .collectionSeries)
    }
    .task {
      guard loadedCollectionId != collectionId else { return }
      await loadCollectionDetails()
      guard !Task.isCancelled else { return }
      loadedCollectionId = collectionId
    }
    .onReceive(NotificationCenter.default.publisher(for: .collectionProjectionDidChange)) {
      notification in
      guard shouldHandleCollectionProjectionChange(notification) else { return }
      Task {
        await loadLocalCollection()
        if item == nil {
          dismiss()
        }
      }
    }
    .onReceive(NotificationCenter.default.publisher(for: .seriesProjectionDidChange)) { notification in
      guard ContentProjectionNotifier.changeReasons(from: notification).contains(.downloadStatus)
      else { return }
      Task {
        await loadLocalCollection()
      }
    }
  }
}

// Helper functions for CollectionDetailView
extension CollectionDetailView {
  private func loadCollectionDetails() async {
    hasError = false
    await loadLocalCollection()
    guard !AppConfig.isOffline else { return }
    do {
      _ = try await SyncService.syncCollection(id: collectionId)
    } catch {
      if case APIError.notFound = error {
        dismiss()
      } else if item == nil, !Task.isCancelled {
        hasError = true
        ErrorManager.shared.alert(error: error)
      }
    }
    await loadLocalCollection()
  }

  @ViewBuilder
  private var collectionLoadFailureView: some View {
    ContentUnavailableView {
      Label("Failed to load collection details", systemImage: AppIcon.loadError)
    } actions: {
      Button(String(localized: "Retry")) {
        Task {
          await loadCollectionDetails()
        }
      }
      .adaptiveButtonStyle(.borderedProminent)
    }
    .frame(maxWidth: .infinity, maxHeight: .infinity)
  }

  private func loadLocalCollection() async {
    guard let database = try? await DatabaseOperator.database() else {
      item = nil
      downloadStatus = .notDownloaded
      return
    }
    item = try? await database.fetchCollectionDisplayItem(
      collectionId: collectionId,
      instanceId: current.instanceId
    )
    downloadStatus = await database.fetchCollectionDownloadSummary(
      collectionId: collectionId,
      instanceId: current.instanceId
    )
  }

  private func reloadAfterDownloadMutation() {
    Task {
      await loadLocalCollection()
    }
  }

  private func shouldHandleCollectionProjectionChange(_ notification: Notification) -> Bool {
    let changedIds = changedCollectionIds(from: notification)
    guard !changedIds.isEmpty else { return true }
    return changedIds.contains(collectionId)
  }

  private func changedCollectionIds(from notification: Notification) -> Set<String> {
    if let ids = notification.userInfo?["collectionIds"] as? Set<String> {
      return ids
    }
    if let ids = notification.userInfo?["collectionIds"] as? [String] {
      return Set(ids)
    }
    if let id = notification.userInfo?["collectionId"] as? String {
      return [id]
    }
    return []
  }

  @MainActor
  private func deleteCollection() async {
    do {
      try await CollectionService.deleteCollection(collectionId: collectionId)
      ErrorManager.shared.notify(message: String(localized: "notification.collection.deleted"))
      dismiss()
    } catch {
      ErrorManager.shared.alert(error: error)
    }
  }

  private func togglePinned() {
    guard let item else { return }
    let nextPinned = !item.isPinned
    Task {
      try? await DatabaseOperator.database().setCollectionPinned(
        collectionId: item.collectionId,
        instanceId: item.instanceId,
        isPinned: nextPinned
      )
      await loadLocalCollection()
    }
  }

  @ViewBuilder
  private var collectionToolbarContent: some View {
    actionsMenu
      .toolbarButtonStyle()
  }

  @ViewBuilder
  private var actionsMenu: some View {
    Menu {
      Button {
        togglePinned()
      } label: {
        Label(
          isPinned ? String(localized: "action.unpinFromTop") : String(localized: "action.pinToTop"),
          systemImage: isPinned ? "pin.slash" : "pin"
        )
      }

      if !current.isLocal,
        current.capabilities.canReadOnline || downloadStatus != .notDownloaded
      {
        Divider()
        Menu {
          CollectionDownloadActionMenuItems(
            status: downloadStatus,
            actions: CollectionOfflineActions(
              collectionId: collectionId,
              instanceId: current.instanceId,
              onMutationCompleted: reloadAfterDownloadMutation
            )
          )
        } label: {
          Label("Offline", systemImage: downloadStatus.icon ?? AppIcon.download)
        }
      }

      if current.capabilities.canEditLists {
        Divider()

        #if os(iOS) || os(macOS)
          if canReorder {
            Button {
              showReorderSheet = true
            } label: {
              Label("Reorder Series", systemImage: "arrow.up.arrow.down")
            }
          }
        #endif

        Button {
          showEditSheet = true
        } label: {
          Label("Edit", systemImage: AppIcon.edit)
        }

        Divider()

        Button(role: .destructive) {
          showDeleteConfirmation = true
        } label: {
          Label("Delete Collection", systemImage: AppIcon.delete)
        }
      }
    } label: {
      Image(systemName: AppIcon.more)
    }
  }
}
