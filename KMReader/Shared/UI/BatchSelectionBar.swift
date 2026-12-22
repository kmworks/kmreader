//
// BatchSelectionBar.swift
//
//

import SwiftUI

/// Bottom-pinned selection toolbar hosted in a scroll container's bottom safe
/// area inset while `BatchSelectionModel` is active. Pair with
/// `.batchSelectionSheets(_:target:)` on the container for sheet/alert hosting.
struct BatchSelectionBar: View {
  let selection: BatchSelectionModel
  let target: BatchSelectionModel.Target

  @AppStorage("currentAccount") private var current: Current = .init()

  private var seriesId: String? {
    if case .seriesBooks(let seriesId) = target {
      return seriesId
    }
    return nil
  }

  private var addLabel: String {
    target.isSeries
      ? String(localized: "Add to Collection")
      : String(localized: "Add to Read List")
  }

  private var komfMatchLabel: String? {
    guard target.isSeries, KomfIntegrationStore.shared.isAvailable else { return nil }
    return String(localized: "Match with komf")
  }

  var body: some View {
    #if os(iOS) || os(macOS)
      Group {
        if selection.mode == .membership {
          SelectionToolbar(
            selectedCount: selection.selectedCount,
            totalCount: selection.candidateIds.count,
            memberCount: selection.memberCount,
            isDeleting: selection.isDeletingMembers,
            onSelectAll: selection.toggleSelectAll,
            onDelete: removeSelectedMembers,
            onCancel: selection.exit
          )
        } else {
          SelectionActionsToolbar(
            selection: selection,
            target: target,
            selectedCount: selection.selectedCount,
            totalCount: selection.candidateIds.count,
            isSubmitting: selection.controller.isRunning,
            completedCount: selection.controller.completedCount,
            runningTotalCount: selection.controller.totalCount,
            addLabel: addLabel,
            editLabel: current.isLocal ? nil : String(localized: "Edit Metadata"),
            deleteLabel: current.capabilities.canManageServer ? String(localized: "Delete Files") : nil,
            komfMatchLabel: komfMatchLabel,
            onSelectAll: selection.toggleSelectAll,
            onMarkRead: { markSelected(read: true) },
            onMarkUnread: { markSelected(read: false) },
            onAdd: {
              deferMenuActionPresentation { selection.showMembershipPicker = true }
            },
            onEdit: {
              deferMenuActionPresentation { selection.showBatchEditor = true }
            },
            onDelete: {
              deferMenuActionPresentation { selection.showDeleteConfirmation = true }
            },
            onKomfMatch: {
              Task { await selection.matchSeriesWithKomf() }
            },
            onCancel: selection.exit
          )
        }
      }
      .padding(.horizontal)
      .padding(.vertical, 10)
      .frame(maxWidth: .infinity)
      .background(.bar)
      .overlay(alignment: .top) {
        Divider()
      }
      .transition(.opacity.combined(with: .move(edge: .bottom)))
    #else
      EmptyView()
    #endif
  }

  private func markSelected(read: Bool) {
    Task {
      if target.isSeries {
        await selection.markSeries(read: read)
      } else {
        await selection.markBooks(
          read: read,
          instanceId: current.instanceId,
          seriesId: seriesId
        )
      }
    }
  }

  private func removeSelectedMembers() {
    switch target {
    case .readListBooks(let readListId):
      Task { await selection.removeBooksFromReadList(readListId: readListId) }
    case .collectionSeries(let collectionId):
      Task { await selection.removeSeriesFromCollection(collectionId: collectionId) }
    case .books, .seriesBooks, .series:
      break
    }
  }
}
