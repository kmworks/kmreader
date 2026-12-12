//
// ReadListReorderSheet.swift
//
//

import SwiftUI

#if os(iOS) || os(macOS)
  struct ReadListReorderSheet: View {
    let readListId: String
    let initialBookIds: [String]

    @AppStorage("currentAccount") private var current: Current = .init()
    @Environment(\.dismiss) private var dismiss

    @State private var orderedIds: [String]
    @State private var titlesById: [String: String] = [:]
    @State private var subtitlesById: [String: String] = [:]
    @State private var isSaving = false
    #if os(iOS)
      @State private var editMode: EditMode = .active
    #endif

    init(readListId: String, initialBookIds: [String]) {
      self.readListId = readListId
      self.initialBookIds = initialBookIds
      _orderedIds = State(initialValue: initialBookIds)
    }

    private var hasChanges: Bool {
      orderedIds != initialBookIds
    }

    var body: some View {
      SheetView(title: String(localized: "Reorder Books"), size: .large) {
        List {
          ForEach(orderedIds, id: \.self) { bookId in
            HStack(spacing: 12) {
              ThumbnailImage(id: bookId, type: .book, width: 44)
              VStack(alignment: .leading, spacing: 2) {
                Text(titlesById[bookId] ?? bookId)
                  .lineLimit(2)
                if let subtitle = subtitlesById[bookId], !subtitle.isEmpty {
                  Text(subtitle)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                }
              }
            }
            .contextMenu {
              reorderMenuItems(for: bookId)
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
    private func reorderMenuItems(for bookId: String) -> some View {
      if let index = orderedIds.firstIndex(of: bookId) {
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
        let loaded = try? await database.fetchReadListBookTitles(
          readListId: readListId, instanceId: current.instanceId)
      else { return }
      if orderedIds == initialBookIds {
        orderedIds = loaded.orderedIds
      }
      titlesById = loaded.titlesById
      subtitlesById = loaded.subtitlesById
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
          try await ReadListService.reorderReadList(
            readListId: readListId, bookIds: orderedIds)
          ErrorManager.shared.notify(
            message: String(localized: "notification.readList.updated"))
          dismiss()
        } catch {
          ErrorManager.shared.alert(error: error)
        }
        isSaving = false
      }
    }
  }
#endif
