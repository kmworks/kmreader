//
// BatchSelectionModel.swift
//
//

import SwiftUI

/// Selection session shared between a scrollable list and the bottom-pinned
/// `BatchSelectionBar` hosted by the enclosing scroll container.
@MainActor
@Observable
final class BatchSelectionModel {
  enum Mode: Equatable {
    /// Batch operations (`SelectionActionsToolbar`).
    case actions
    /// Member removal from a read list or collection (`SelectionToolbar`).
    case membership
  }

  enum Target: Equatable {
    case books
    case seriesBooks(seriesId: String)
    case readListBooks(readListId: String)
    case series
    case collectionSeries(collectionId: String)

    var isSeries: Bool {
      switch self {
      case .series, .collectionSeries:
        return true
      case .books, .seriesBooks, .readListBooks:
        return false
      }
    }
  }

  var mode: Mode?
  var selectedIds: Set<String> = []
  /// Selectable IDs in display order (full membership on unfiltered detail
  /// pages, loaded window everywhere else). Published by the owning list.
  var candidateIds: [String] = []
  /// Size of the whole read list or collection, which removal must not empty.
  var memberCount = 0
  let controller = BatchOperationController()
  var isDeletingMembers = false

  var showMembershipPicker = false
  var showBatchEditor = false
  var showDeleteConfirmation = false

  /// Bumped after a completed mutation so the owning list reloads its content.
  private(set) var reloadID = UUID()
  /// Members confirmed removed from their read list or collection in the mutation
  /// that bumped `reloadID`. The list evicts them at once so a failed reload can
  /// never offer them for selection again.
  private(set) var removedMemberIds: Set<String> = []

  var isActive: Bool {
    mode != nil
  }

  /// Selected IDs the list still offers, in display order. Batch actions and
  /// counts use this so they never reach an item the list no longer shows.
  var selectedIdsInDisplayOrder: [String] {
    candidateIds.filter(selectedIds.contains)
  }

  var selectedCount: Int {
    selectedIdsInDisplayOrder.count
  }

  /// Selectable IDs of a detail page. The membership stored on the device can
  /// lag behind the loaded rows, so rows it lacks are appended. A filter leaves
  /// only the loaded rows.
  static func candidateIds(members: [String], loaded: [String], isFiltered: Bool) -> [String] {
    guard !isFiltered else { return loaded }
    let memberIds = Set(members)
    return members + loaded.filter { !memberIds.contains($0) }
  }

  func enter(_ newMode: Mode = .actions) {
    withAnimation(.appCurve(0.25)) {
      selectedIds.removeAll()
      mode = newMode
    }
  }

  func exit() {
    withAnimation(.appCurve(0.25)) {
      mode = nil
      selectedIds.removeAll()
    }
  }

  func clearSelection() {
    selectedIds.removeAll()
  }

  func toggleSelectAll() {
    if selectedCount == candidateIds.count {
      selectedIds.removeAll()
    } else {
      selectedIds = Set(candidateIds)
    }
  }

  /// Keeps failed items selected for retry, exits when everything succeeded,
  /// and notifies the owning list to reload. Ignored if the session already exited.
  func finish(_ failedIds: Set<String>) {
    finish(failedIds, removedIds: [])
  }

  /// Finishes a read-list or collection member removal, recording the removed
  /// IDs so the owning list evicts them before it reloads.
  func finishRemoval(removedIds: Set<String>) {
    finish([], removedIds: removedIds)
  }

  private func finish(_ failedIds: Set<String>, removedIds: Set<String>) {
    guard mode != nil else { return }
    withAnimation(.appCurve(0.25)) {
      selectedIds = failedIds
      if failedIds.isEmpty {
        mode = nil
      }
    }
    self.removedMemberIds = removedIds
    reloadID = UUID()
  }
}
