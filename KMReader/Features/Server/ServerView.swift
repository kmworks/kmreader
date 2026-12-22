//
// ServerView.swift
//
//

import Flow
import SwiftUI

struct ServerView: View {
  let authViewModel: AuthViewModel
  @AppStorage("currentAccount") private var current: Current = .init()
  @AppStorage("taskQueueStatus") private var taskQueueStatus: TaskQueueSSEDto = TaskQueueSSEDto()
  @AppStorage("isOffline") private var isOffline: Bool = false
  @State private var showingUpdatePassword = false
  @State private var isCheckingConnection = false

  var body: some View {
    ScrollView {
      VStack(alignment: .leading, spacing: 16) {
        ServerCardView(authViewModel: authViewModel)
        if current.capabilities.canManageServer || current.capabilities.canManageLocalLibrary {
          managementSection
        }
        if !current.isLocal {
          accountSection
          Button {
            if isOffline {
              Task {
                await reconnect()
              }
            } else {
              authViewModel.enterOfflineMode()
            }
          } label: {
            if isCheckingConnection {
              LoadingIcon()
            } else {
              Label(
                isOffline
                  ? String(localized: "Reconnect")
                  : String(localized: "Enter Offline Mode"),
                systemImage: isOffline ? AppIcon.connectionOnline : AppIcon.connectionOffline)
            }
          }
          .adaptiveButtonStyle(.bordered)
          .disabled(isCheckingConnection)
        }
      }
      .padding(.horizontal)
      .padding(.vertical, 12)
    }
    .platformNavigationTitle(String(localized: "tab.server"))
  }

  private func reconnect() async {
    isCheckingConnection = true
    _ = await authViewModel.reconnect()
    isCheckingConnection = false
  }

  private var managementSection: some View {
    VStack(alignment: .leading, spacing: 12) {
      Text(String(localized: "Management"))
        .font(.headline)

      LazyVGrid(columns: actionColumns, spacing: actionGridSpacing) {
        NavigationLink(value: NavDestination.settingsLibraries) {
          ServerActionTile(
            title: ServerSection.libraries.title,
            systemImage: ServerSection.libraries.icon,
            color: ServerSection.libraries.color
          )
        }
        .adaptiveButtonStyle(.plain)

        if current.capabilities.canManageServer {
          NavigationLink(value: NavDestination.settingsServerInfo) {
            ServerActionTile(
              title: ServerSection.serverInfo.title,
              systemImage: ServerSection.serverInfo.icon,
              color: ServerSection.serverInfo.color,
              badge: taskQueueStatus.count > 0 ? "\(taskQueueStatus.count)" : nil,
              badgeColor: Color.secondary
            )
          }
          .adaptiveButtonStyle(.plain)

          NavigationLink(value: NavDestination.settingsHistory) {
            ServerActionTile(
              title: ServerSection.history.title,
              systemImage: ServerSection.history.icon,
              color: ServerSection.history.color
            )
          }
          .adaptiveButtonStyle(.plain)

          NavigationLink(value: NavDestination.settingsMedia) {
            ServerActionTile(
              title: ServerSection.media.title,
              systemImage: ServerSection.media.icon,
              color: ServerSection.media.color
            )
          }
          .adaptiveButtonStyle(.plain)
        }
      }
    }
  }

  private var accountSection: some View {
    VStack(alignment: .leading, spacing: 12) {
      Text(ServerSection.account.title)
        .font(.headline)

      accountDetailsCard

      LazyVGrid(columns: actionColumns, spacing: actionGridSpacing) {
        if !current.userId.isEmpty {
          Button {
            showingUpdatePassword = true
          } label: {
            ServerActionTile(
              title: String(localized: "account.details.changePassword"),
              systemImage: "key",
              color: .orange
            )
          }
          .adaptiveButtonStyle(.plain)
        }

        NavigationLink(value: NavDestination.settingsApiKey) {
          ServerActionTile(
            title: ServerSection.apiKeys.title,
            systemImage: ServerSection.apiKeys.icon,
            color: ServerSection.apiKeys.color
          )
        }
        .adaptiveButtonStyle(.plain)

        NavigationLink(value: NavDestination.settingsAccountSessions) {
          ServerActionTile(
            title: ServerSection.accountSessions.title,
            systemImage: ServerSection.accountSessions.icon,
            color: ServerSection.accountSessions.color
          )
        }
        .adaptiveButtonStyle(.plain)

        #if os(iOS) || os(macOS)
          NavigationLink(value: NavDestination.settingsTrackers) {
            ServerActionTile(
              title: ServerSection.trackers.title,
              systemImage: ServerSection.trackers.icon,
              color: ServerSection.trackers.color
            )
          }
          .adaptiveButtonStyle(.plain)
        #endif

        NavigationLink(value: NavDestination.settingsAuthenticationActivity) {
          ServerActionTile(
            title: ServerSection.authenticationActivity.title,
            systemImage: ServerSection.authenticationActivity.icon,
            color: ServerSection.authenticationActivity.color
          )
        }
        .adaptiveButtonStyle(.plain)
      }
    }
  }

  private var accountDetailsCard: some View {
    VStack(alignment: .leading, spacing: 12) {
      HStack(alignment: .top) {
        VStack(alignment: .leading, spacing: 4) {
          Text(String(localized: "User"))
            .font(.caption)
            .foregroundColor(.secondary)

          if !current.username.isEmpty {
            Text(current.username)
              .font(.headline)
              .lineLimit(2)
          }
        }
      }

      if !current.userRoles.isEmpty {
        VStack(alignment: .leading, spacing: 8) {
          Text(String(localized: "Roles"))
            .font(.caption)
            .foregroundColor(.secondary)

          HFlow(spacing: 8) {
            ForEach(current.userRoles, id: \.self) { role in
              RoleBadge(role: role)
            }
          }
        }
      } else if !current.userId.isEmpty {
        VStack(alignment: .leading, spacing: 8) {
          Text(String(localized: "Roles"))
            .font(.caption)
            .foregroundColor(.secondary)

          Text(String(localized: "user.role.none"))
            .foregroundColor(.secondary)
            .italic()
        }
      }

    }
    .padding(12)
    .background(.thinMaterial)
    .clipShape(RoundedRectangle(cornerRadius: 14))
    .sheet(isPresented: $showingUpdatePassword) {
      UpdatePasswordSheet(authViewModel: authViewModel)
        .presentationDetents([.medium])
    }
  }

  private var actionGridSpacing: CGFloat {
    #if os(tvOS)
      return 24
    #else
      return 12
    #endif
  }

  private var actionColumns: [GridItem] {
    #if os(tvOS)
      return [
        GridItem(
          .adaptive(minimum: 360, maximum: 480),
          spacing: actionGridSpacing
        )
      ]
    #else
      return [GridItem(.adaptive(minimum: 160), spacing: actionGridSpacing)]
    #endif
  }
}
