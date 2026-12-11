//
// View+BatchSelection.swift
//
//

import SwiftUI

private struct BatchSelectionSheetsModifier: ViewModifier {
  @Bindable var selection: BatchSelectionModel
  let target: BatchSelectionModel.Target

  @AppStorage("currentAccount") private var current: Current = .init()

  private var deleteAlertTitle: LocalizedStringKey {
    target.isSeries ? "Delete Series Files" : "Delete Book Files"
  }

  private var deleteConfirmationMessage: LocalizedStringKey {
    target.isSeries
      ? "batch.series.deleteConfirmation \(selection.selectedIds.count)"
      : "batch.books.deleteConfirmation \(selection.selectedIds.count)"
  }

  func body(content: Content) -> some View {
    #if os(iOS) || os(macOS)
      content
        .sheet(isPresented: $selection.showMembershipPicker) {
          if target.isSeries {
            CollectionPickerSheet(
              seriesIds: selection.selectedIdsInDisplayOrder,
              onSelect: { collectionId in
                selection.addSeriesToCollection(collectionId: collectionId)
              },
              onCreate: { _ in selection.exit() }
            )
          } else {
            ReadListPickerSheet(
              bookIds: selection.selectedIdsInDisplayOrder,
              onSelect: { readListId in
                selection.addBooksToReadList(readListId: readListId)
              },
              onCreate: { _ in selection.exit() }
            )
          }
        }
        .sheet(isPresented: $selection.showBatchEditor) {
          if target.isSeries {
            SeriesBatchEditSheet(
              seriesIds: selection.selectedIdsInDisplayOrder,
              onCompleted: selection.finish
            )
          } else {
            BookBatchEditSheet(
              bookIds: selection.selectedIdsInDisplayOrder,
              onCompleted: selection.finish
            )
          }
        }
        .alert(deleteAlertTitle, isPresented: $selection.showDeleteConfirmation) {
          Button("Cancel", role: .cancel) {}
          Button("Delete", role: .destructive) {
            Task {
              if target.isSeries {
                await selection.deleteSeriesFiles(instanceId: current.instanceId)
              } else {
                await selection.deleteBookFiles(instanceId: current.instanceId)
              }
            }
          }
        } message: {
          Text(deleteConfirmationMessage)
        }
    #else
      content
    #endif
  }
}

extension View {
  /// Hosts the sheets and alerts for a `BatchSelectionBar` on a persistent
  /// ancestor so they dismiss cleanly while selection mode exits.
  func batchSelectionSheets(
    _ selection: BatchSelectionModel,
    target: BatchSelectionModel.Target
  ) -> some View {
    modifier(BatchSelectionSheetsModifier(selection: selection, target: target))
  }
}
