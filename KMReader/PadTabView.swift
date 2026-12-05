//
// PadTabView.swift
//
//

import SwiftUI

#if os(iOS)
  @available(iOS 18.0, *)
  struct PadTabView: View {
    /// Library tabs are keyed by library id alone: count updates rebuild the
    /// label without invalidating the selection. Aggregate tabs carry their
    /// scope (only `.all`/`.pinned` occur).
    private enum PadTab: Hashable {
      case home
      case offline
      case server
      case libraries(LibraryBrowseScope)
      case library(String)
      case lists
      case settings
    }

    let context: AppViewContext

    @AppStorage("currentAccount") private var current: Current = .init()
    @AppStorage("dashboard") private var dashboard: DashboardConfiguration = .init()

    @State private var store = SidebarItemsStore()
    @State private var scopeSelectionStore = LibraryScopeSelectionStore.shared
    @State private var selection: PadTab = .home
    @State private var homePath = NavigationPath()

    var body: some View {
      TabView(selection: $selection) {
        Tab(TabItem.home.title, systemImage: TabItem.home.icon, value: PadTab.home) {
          PushableNavigationStack(path: $homePath) {
            rootContent(for: .home)
          }
        }
        if !current.isLocal {
          Tab(TabItem.offline.title, systemImage: TabItem.offline.icon, value: PadTab.offline) {
            PushableNavigationStack {
              rootContent(for: .offline)
            }
          }
        }

        // Sections always render after every plain tab in the sidebar,
        // regardless of declaration order.
        if !store.libraries.isEmpty {
          // The aggregate tabs lead the Libraries section itself: splitting
          // them into their own section makes the tab bar's Libraries item
          // land on the first library instead of the aggregates. The pinned
          // aggregate leads while pins exist, so that item opens the pinned
          // scope (the default everywhere else) rather than All Libraries.
          TabSection(String(localized: "Libraries")) {
            if !dashboard.libraryIds.isEmpty {
              Tab(value: PadTab.libraries(.pinned)) {
                PushableNavigationStack {
                  rootContent(for: .browse(scope: .pinned))
                }
              } label: {
                Text(String(localized: "library.scope.pinned", defaultValue: "Pinned"))
              }
            }
            Tab(value: PadTab.libraries(.all)) {
              PushableNavigationStack {
                rootContent(for: .browse(scope: .all))
              }
            } label: {
              Text(String(localized: "All Libraries"))
            }
            ForEach(store.libraries) { library in
              Tab(value: PadTab.library(library.libraryId)) {
                PushableNavigationStack {
                  rootContent(for: .browseLibrary(selection: LibrarySelection(sidebarItem: library)))
                }
              } label: {
                Text(library.name)
              }
            }
          }
        }

        Tab(
          String(localized: "tab.lists", defaultValue: "Lists"), systemImage: ContentIcon.lists,
          value: PadTab.lists
        ) {
          PushableNavigationStack {
            rootContent(for: .browseLists)
          }
        }

        if !current.isLocal {
          Tab(TabItem.server.title, systemImage: TabItem.server.icon, value: PadTab.server) {
            PushableNavigationStack {
              rootContent(for: .server)
            }
          }
        }

        Tab(TabItem.settings.title, systemImage: TabItem.settings.icon, value: PadTab.settings) {
          PushableNavigationStack {
            rootContent(for: .settings)
          }
        }
      }
      .tabViewStyle(.sidebarAdaptable)
      .tabBarMinimizeBehaviorIfAvailable()
      .task(id: current.instanceId) {
        await store.load(instanceId: current.instanceId)
      }
      .onReceive(NotificationCenter.default.publisher(for: .sidebarProjectionDidChange)) {
        notification in
        guard notification.userInfo?["instanceId"] as? String == current.instanceId else { return }
        Task {
          await store.load(instanceId: current.instanceId)
        }
      }
      .onChange(of: store.libraries) { _, libraries in
        LibraryScopeSelectionStore.shared.librariesDidChange(
          libraries, pinnedIds: dashboard.libraryIds, instanceId: current.instanceId)
        reconcileBrowseScope()
      }
      .onChange(of: current.isLocal) { _, isLocal in
        if isLocal && (selection == .offline || selection == .server) {
          selection = .home
        }
      }
      .onChange(of: dashboard.libraryIds) { _, pinnedIds in
        // The Pinned tab only exists while pins do; an emptied pinned set is
        // the full set, which the All tab already represents.
        if pinnedIds.isEmpty, selection == .libraries(.pinned) {
          selection = .libraries(.all)
        }
      }
      .onChange(of: selection) { _, tab in
        guard let scope = browseScope(for: tab) else { return }
        scopeSelectionStore.scope = scope
      }
      .onChange(of: scopeSelectionStore.scope) { _, _ in
        reconcileBrowseScope()
      }
      .deepLinkRouting(
        selection: $selection,
        path: $homePath,
        home: .home,
        downloads: .offline,
        searchDestination: .browseSearch
      )
    }

    @ViewBuilder
    private func rootContent(for destination: NavDestination) -> some View {
      destination.content(context: context)
        .environment(\.browseLibrarySelection, destination.librarySelection)
        .environment(\.libraryScopeBinding, destination.libraryScopeBinding(apply: applyScope))
        .environment(\.readerActions, context.readerActions)
        .handleNavigation(context: context)
    }

    /// Applies in-page scope picks to the tab selection: choosing a library
    /// switches to its tab; choosing All/Pinned switches to the matching
    /// aggregate tab.
    private func applyScope(_ scope: LibraryBrowseScope) {
      scopeSelectionStore.scope = scope
      reconcileBrowseScope()
      guard let libraryId = scope.libraryId,
        !store.libraries.contains(where: { $0.libraryId == libraryId })
      else { return }
      Task {
        guard await store.load(instanceId: current.instanceId) else { return }
        LibraryScopeSelectionStore.shared.librariesDidChange(
          store.libraries, pinnedIds: dashboard.libraryIds, instanceId: current.instanceId)
        reconcileBrowseScope()
      }
    }

    private func reconcileBrowseScope() {
      guard browseScope(for: selection) != nil else { return }
      if store.libraries.isEmpty {
        if scopeSelectionStore.scope.libraryId == nil {
          selection = .home
        }
        return
      }
      selectBrowseScope(scopeSelectionStore.scope)
    }

    private func browseScope(for tab: PadTab) -> LibraryBrowseScope? {
      switch tab {
      case .libraries(let scope):
        return scope
      case .library(let libraryId):
        return .library(libraryId)
      default:
        return nil
      }
    }

    private func selectBrowseScope(_ scope: LibraryBrowseScope) {
      switch scope {
      case .library(let libraryId):
        guard store.libraries.contains(where: { $0.libraryId == libraryId }) else { return }
        selection = .library(libraryId)
      case .pinned, .all:
        // The Pinned tab is hidden while the pinned set is empty; an emptied
        // pinned set is the full set, which the All tab already represents.
        selection = .libraries(scope == .pinned && dashboard.libraryIds.isEmpty ? .all : scope)
      }
    }
  }
#endif
