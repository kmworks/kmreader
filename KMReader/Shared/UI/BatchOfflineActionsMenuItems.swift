//
// BatchOfflineActionsMenuItems.swift
//
//

import SwiftUI

/// Offline download and policy entries inside the batch selection More menu.
struct BatchOfflineActionsMenuItems: View {
  let selection: BatchSelectionModel
  let target: BatchSelectionModel.Target

  @AppStorage("currentAccount") private var current: Current = .init()

  private static let limitPresets: [Int] = [1, 3, 5, 10, 25, 50, 0]

  var body: some View {
    if !current.isLocal {
      if target.isSeries {
        if current.capabilities.canReadOnline {
          Menu {
            Button {
              Task { await selection.downloadSeries(instanceId: current.instanceId) }
            } label: {
              Label("Download All", systemImage: AppIcon.download)
            }

            Menu {
              ForEach(Self.limitPresets, id: \.self) { value in
                Button {
                  Task {
                    await selection.downloadSeries(
                      instanceId: current.instanceId, unreadLimit: value)
                  }
                } label: {
                  Text(OfflinePolicy.limitTitle(value))
                }
              }
            } label: {
              Label("Download Unread", systemImage: "book.circle")
            }
          } label: {
            Label("Download", systemImage: AppIcon.download)
          }

          Menu {
            Button {
              Task {
                await selection.updateSeriesOfflinePolicy(
                  instanceId: current.instanceId, policy: .manual)
              }
            } label: {
              Label(OfflinePolicy.manual.label, systemImage: OfflinePolicy.manual.icon)
            }

            Menu {
              ForEach(Self.limitPresets, id: \.self) { value in
                Button {
                  Task {
                    await selection.updateSeriesOfflinePolicy(
                      instanceId: current.instanceId, policy: .unreadOnly, limit: value)
                  }
                } label: {
                  Text(OfflinePolicy.limitTitle(value))
                }
              }
            } label: {
              Label(OfflinePolicy.unreadOnly.label, systemImage: OfflinePolicy.unreadOnly.icon)
            }

            Button {
              Task {
                await selection.updateSeriesOfflinePolicy(
                  instanceId: current.instanceId, policy: .all)
              }
            } label: {
              Label(OfflinePolicy.all.label, systemImage: OfflinePolicy.all.icon)
            }
          } label: {
            Label("Offline Policy", systemImage: "infinity")
          }
        }

        Divider()

        Button {
          Task { await selection.cancelSeriesDownloads(instanceId: current.instanceId) }
        } label: {
          Label("Cancel Download", systemImage: "xmark.circle")
        }

        Button(role: .destructive) {
          Task {
            await selection.removeSeriesDownloads(instanceId: current.instanceId, readOnly: true)
          }
        } label: {
          Label("Remove Read", systemImage: "trash.circle")
        }

        Button(role: .destructive) {
          Task {
            await selection.removeSeriesDownloads(instanceId: current.instanceId, readOnly: false)
          }
        } label: {
          Label("Remove Downloaded", systemImage: AppIcon.delete)
        }
      } else {
        if current.capabilities.canReadOnline {
          Button {
            Task { await selection.downloadBooks(instanceId: current.instanceId) }
          } label: {
            Label("Download", systemImage: AppIcon.download)
          }
        }

        Button {
          Task { await selection.cancelBooksDownloads(instanceId: current.instanceId) }
        } label: {
          Label("Cancel Download", systemImage: "xmark.circle")
        }

        Button(role: .destructive) {
          Task { await selection.removeBooksDownloads(instanceId: current.instanceId) }
        } label: {
          Label("Remove Downloaded", systemImage: AppIcon.delete)
        }
      }

      Divider()
    }
  }
}
