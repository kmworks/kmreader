//
// SettingsView.swift
//
//

import SwiftUI

struct SettingsView: View {
  let authViewModel: AuthViewModel

  @AppStorage("currentAccount") private var current: Current = .init()
  @AppStorage("taskQueueStatus") private var taskQueueStatus: TaskQueueSSEDto = TaskQueueSSEDto()

  /// iPhone has no Server tab; the current-server card and server
  /// management/account entries live in Settings instead.
  /// iPad keeps the sidebar Server page, tvOS keeps its Server tab.
  private var showsServerSections: Bool {
    #if os(iOS)
      return !PlatformHelper.isPad
    #else
      return false
    #endif
  }

  var body: some View {
    Form {
      if showsServerSections {
        Section {
          SettingsServerCardView(authViewModel: authViewModel)
        }

        Section {
          if current.capabilities.canManageServer || current.capabilities.canManageLocalLibrary {
            NavigationLink(value: NavDestination.settingsLibraries) {
              SettingsBadgeRow(
                title: ServerSection.libraries.title,
                icon: ServerSection.libraries.icon,
                color: ServerSection.libraries.color
              )
            }
          }
          if !current.isLocal {
            NavigationLink(value: NavDestination.settingsAccount) {
              SettingsBadgeRow(
                title: ServerSection.account.title,
                icon: ServerSection.account.icon,
                color: ServerSection.account.color
              )
            }
          }
        }
      }

      Section {
        NavigationLink(value: NavDestination.settingsAppearance) {
          SettingsSectionRow(section: .appearance)
        }
        NavigationLink(value: NavDestination.settingsBrowse) {
          SettingsSectionRow(section: .browse)
        }
        NavigationLink(value: NavDestination.settingsDashboard) {
          SettingsSectionRow(section: .dashboard)
        }
      }

      Section {
        NavigationLink(value: NavDestination.settingsReadingStats) {
          SettingsSectionRow(section: .readingStats)
        }
      }

      Section {
        NavigationLink(value: NavDestination.settingsReading) {
          SettingsSectionRow(section: .reading)
        }
        NavigationLink(value: NavDestination.settingsDivinaReader) {
          SettingsSectionRow(section: .divinaReader)
        }
        #if os(iOS) || os(macOS)
          NavigationLink(value: NavDestination.settingsMangaTools) {
            SettingsSectionRow(section: .mangaTools)
          }
          NavigationLink(value: NavDestination.settingsPdfReader) {
            SettingsSectionRow(section: .pdfReader)
          }
        #endif
        #if os(iOS)
          NavigationLink(value: NavDestination.settingsEpubTheme) {
            SettingsSectionRow(section: .epubTheme)
          }
          NavigationLink(value: NavDestination.settingsEpubSettings) {
            SettingsSectionRow(section: .epubSettings)
          }
        #endif
      }

      if showsServerSections, current.capabilities.canManageServer {
        Section {
          NavigationLink(value: NavDestination.settingsServerInfo) {
            SettingsBadgeRow(
              title: ServerSection.serverInfo.title,
              icon: ServerSection.serverInfo.icon,
              color: ServerSection.serverInfo.color,
              badge: taskQueueStatus.count > 0 ? "\(taskQueueStatus.count)" : nil,
              badgeColor: .secondary
            )
          }
          NavigationLink(value: NavDestination.settingsHistory) {
            SettingsBadgeRow(
              title: ServerSection.history.title,
              icon: ServerSection.history.icon,
              color: ServerSection.history.color
            )
          }
          NavigationLink(value: NavDestination.settingsMedia) {
            SettingsBadgeRow(
              title: ServerSection.media.title,
              icon: ServerSection.media.icon,
              color: ServerSection.media.color
            )
          }
        }
      }

      Section {
        if !current.isLocal {
          NavigationLink(value: NavDestination.settingsSSE) {
            SettingsSectionRow(section: .sse)
          }
        }
        #if os(iOS)
          NavigationLink(value: NavDestination.settingsSystemFeatures) {
            SettingsSectionRow(section: .systemFeatures)
          }
        #endif
      }

      Section {
        #if os(iOS) || os(macOS)
          NavigationLink(value: NavDestination.settingsNetwork) {
            SettingsSectionRow(section: .network)
          }
        #endif
        NavigationLink(value: NavDestination.settingsCache) {
          SettingsSectionRow(section: .cache)
        }

        NavigationLink(value: NavDestination.settingsLogs) {
          SettingsSectionRow(section: .logs)
        }
      }

      Section {
        NavigationLink(value: NavDestination.settingsAbout) {
          SettingsSectionRow(section: .about)
        }
      }
    }
    .formStyle(.grouped)
    .platformNavigationTitle(String(localized: "title.settings"))
    .toolbar {
      if !current.isLocal {
        ToolbarItem(placement: .confirmationAction) {
          ConnectionStatusButton(authViewModel: authViewModel)
        }
      }
    }
  }
}
