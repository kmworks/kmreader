//
// LibraryRowView.swift
//
//

import SwiftUI

struct LibraryRowView: View {
  @AppStorage("isOffline") private var isOffline: Bool = false
  @AppStorage("currentAccount") private var current: Current = .init()
  let library: SidebarLibraryItem
  let selectionEnabled: Bool
  let isSelected: Bool
  let onSelect: (() -> Void)?
  let onAction: (LibraryAction) -> Void
  let onEdit: (() -> Void)?
  let onDelete: (() -> Void)?
  let onRescan: (() -> Void)?

  init(
    library: SidebarLibraryItem,
    selectionEnabled: Bool = false,
    isSelected: Bool,
    onSelect: (() -> Void)? = nil,
    onAction: @escaping (LibraryAction) -> Void,
    onEdit: (() -> Void)? = nil,
    onDelete: (() -> Void)? = nil,
    onRescan: (() -> Void)? = nil
  ) {
    self.library = library
    self.selectionEnabled = selectionEnabled
    self.isSelected = isSelected
    self.onSelect = onSelect
    self.onAction = onAction
    self.onEdit = onEdit
    self.onDelete = onDelete
    self.onRescan = onRescan
  }

  var body: some View {
    let rowContent = HStack(spacing: 12) {
      LibraryRowTextContent(
        name: library.name,
        fileSize: library.fileSize,
        metricsText: LibraryMetricsText.metrics(for: library)
      )

      Spacer()

      if selectionEnabled {
        LibrarySelectionIndicator(isSelected: isSelected)
      }
    }
    .contentShape(Rectangle())

    Group {
      if let onSelect {
        Button {
          onSelect()
        } label: {
          rowContent
        }
        .buttonStyle(.plain)
      } else {
        rowContent
      }
    }
    .contextMenu {
      if current.isLocal {
        if library.libraryId != LocalInstance.defaultLibraryId, let onEdit {
          Button {
            onEdit()
          } label: {
            Label(
              String(localized: "library.action.edit", defaultValue: "Edit Library"),
              systemImage: AppIcon.edit)
          }
        }
        if let onRescan {
          Button {
            onRescan()
          } label: {
            Label(String(localized: "Rescan Library"), systemImage: AppIcon.refresh)
          }
        }
        if library.libraryId != LocalInstance.defaultLibraryId, let onDelete {
          Divider()
          Button(role: .destructive) {
            onDelete()
          } label: {
            Label(String(localized: "Remove from KMReader"), systemImage: AppIcon.delete)
          }
        }
      } else if current.capabilities.canManageServer && !isOffline {
        if let onEdit {
          Button {
            onEdit()
          } label: {
            Label(
              String(localized: "library.action.edit", defaultValue: "Edit Library"),
              systemImage: AppIcon.edit)
          }

          Divider()
        }

        ForEach(LibraryAction.allCases, id: \.self) { action in
          Button {
            onAction(action)
          } label: {
            action.label
          }
        }

        if let onDelete {
          Divider()

          Button(role: .destructive) {
            onDelete()
          } label: {
            Label(String(localized: "Delete Library"), systemImage: AppIcon.delete)
          }
        }
      }
    }
  }
}
