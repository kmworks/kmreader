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
  /// Selectable IDs in display order (loaded window on browse/dashboard pages,
  /// full membership on detail pages). Published by the owning list.
  var candidateIds: [String] = []
  let controller = BatchOperationController()
  var isDeletingMembers = false

  var showMembershipPicker = false
  var showBatchEditor = false
  var showDeleteConfirmation = false

  /// Bumped after a completed mutation so the owning list reloads its content.
  private(set) var reloadID = UUID()

  var isActive: Bool {
    mode != nil
  }

  /// Selected IDs in display order, so list/collection appends keep that order.
  var selectedIdsInDisplayOrder: [String] {
    candidateIds.filter(selectedIds.contains)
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
    if selectedIds.count == candidateIds.count {
      selectedIds.removeAll()
    } else {
      selectedIds = Set(candidateIds)
    }
  }

  /// Keeps failed items selected for retry, exits when everything succeeded,
  /// and notifies the owning list to reload. Ignored if the session already exited.
  func finish(_ failedIds: Set<String>) {
    guard mode != nil else { return }
    withAnimation(.appCurve(0.25)) {
      selectedIds = failedIds
      if failedIds.isEmpty {
        mode = nil
      }
    }
    reloadID = UUID()
  }
}
