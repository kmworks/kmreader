//
// CollectionDownloadActionsSection.swift
//
//

import SwiftUI

struct CollectionDownloadActionsSection: View {
  let collectionId: String
  let status: SeriesDownloadStatus
  var onMutationCompleted: (() -> Void)? = nil

  @AppStorage("currentAccount") private var current: Current = .init()
  @Environment(\.detailHeroCentered) private var heroCentered

  private var offlineActions: CollectionOfflineActions {
    CollectionOfflineActions(
      collectionId: collectionId,
      instanceId: current.instanceId,
      onMutationCompleted: onMutationCompleted
    )
  }

  private var hasDownloadActions: Bool {
    !SeriesDownloadAction.availableActions(
      for: status, canDownload: current.capabilities.canReadOnline
    ).isEmpty
  }

  var body: some View {
    HStack(spacing: 12) {
      if hasDownloadActions {
        Menu {
          CollectionDownloadActionMenuItems(status: status, actions: offlineActions)
        } label: {
          HStack(spacing: 4) {
            Image(systemName: AppIcon.download)
              .font(.caption2)
            Text(String(localized: "Download"))
              .font(.caption)
              .fontWeight(.medium)
              .lineLimit(1)
          }
        }
        .adaptiveButtonStyle(.bordered)
        .optimizedControlSize()
      }

      if !heroCentered {
        Spacer()
      }

      if let icon = status.icon {
        DownloadStatusIcon(systemName: icon, spinning: status.isPending, color: status.displayColor)
          .font(.caption)
          .accessibilityLabel(status.label)
      }
    }
    .frame(maxWidth: .infinity, alignment: heroCentered ? .center : .leading)
    .padding(.vertical, 4)
    .animation(.appCurve(), value: status)
  }
}
