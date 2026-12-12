//
// CollectionReorderSheet.swift
//
//

import SwiftUI

#if os(iOS) || os(macOS)
  struct CollectionReorderSheet: View {
    let collectionId: String
    let initialSeriesIds: [String]

    @AppStorage("currentAccount") private var current: Current = .init()
    @Environment(\.dismiss) private var dismiss

    @State private var orderedIds: [String]
    @State private var titlesById: [String: String] = [:]
    @State private var isSaving = false
    #if os(iOS)
      @State private var editMode: EditMode = .active
    #endif

    init(collectionId: String, initialSeriesIds: [String]) {
      self.collectionId = collectionId
      self.initialSeriesIds = initialSeriesIds
      _orderedIds = State(initialValue: initialSeriesIds)
    }

    private var hasChanges: Bool {
      orderedIds != initialSeriesIds
    }

    var body: some View {
      SheetView(title: String(localized: "Reorder Series"), size: .large) {
        List {
          ForEach(orderedIds, id: \.self) { seriesId in
            HStack(spacing: 12) {
              ThumbnailImage(id: seriesId, type: .series, width: 44)
              Text(titlesById[seriesId] ?? seriesId)
                .lineLimit(2)
            }
            .contextMenu {
              reorderMenuItems(for: seriesId)
            }
          }
          .onMove(perform: moveItems)
        }
        #if os(iOS)
          .environment(\.editMode, $editMode)
        #endif
        .task {
          await loadTitles()
        }
      } controls: {
        Button(action: saveOrder) {
          if isSaving {
            LoadingIcon()
          } else {
            Label(String(localized: "Save"), systemImage: AppIcon.confirm)
          }
        }
        .disabled(isSaving || !hasChanges)
      }
    }

    @ViewBuilder
    private func reorderMenuItems(for seriesId: String) -> some View {
      if let index = orderedIds.firstIndex(of: seriesId) {
        if index > 0 {
          Button {
            moveItem(from: index, to: 0)
          } label: {
            Label(String(localized: "Move to Top"), systemImage: "arrow.up.to.line")
          }
          Button {
            moveItem(from: index, to: index - 1)
          } label: {
            Label(String(localized: "Move Up"), systemImage: "arrow.up")
          }
        }
        if index < orderedIds.count - 1 {
          Button {
            moveItem(from: index, to: index + 2)
          } label: {
            Label(String(localized: "Move Down"), systemImage: "arrow.down")
          }
          Button {
            moveItem(from: index, to: orderedIds.count)
          } label: {
            Label(String(localized: "Move to Bottom"), systemImage: "arrow.down.to.line")
          }
        }
      }
    }

    private func loadTitles() async {
      guard let database = try? await DatabaseOperator.database(),
        let loaded = try? await database.fetchCollectionSeriesTitles(
          collectionId: collectionId, instanceId: current.instanceId)
      else { return }
      if orderedIds == initialSeriesIds {
        orderedIds = loaded.orderedIds
      }
      titlesById = loaded.titlesById
    }

    private func moveItems(from source: IndexSet, to destination: Int) {
      withAnimation(.appCurve()) {
        orderedIds.move(fromOffsets: source, toOffset: destination)
      }
    }

    private func moveItem(from index: Int, to destination: Int) {
      moveItems(from: IndexSet(integer: index), to: destination)
    }

    private func saveOrder() {
      isSaving = true
      Task {
        do {
          try await CollectionService.reorderCollection(
            collectionId: collectionId, seriesIds: orderedIds)
          ErrorManager.shared.notify(
            message: String(localized: "notification.collection.updated"))
          dismiss()
        } catch {
          ErrorManager.shared.alert(error: error)
        }
        isSaving = false
      }
    }
  }
#endif
