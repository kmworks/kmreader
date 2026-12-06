//
// BrowseActionsMenu.swift
//
//

import SwiftUI
import UniformTypeIdentifiers

/// Trailing ellipsis menu for browse pages (Library tab, Browse, Offline) on
/// iOS and macOS: a copy of the chip row's layout / presets / filter entries,
/// plus local-library management actions when in server-less Local Mode.
struct BrowseActionsMenu: View {
  @Binding var layoutMode: BrowseLayoutMode
  let showsPresets: Bool
  /// Off while a fixed-type search page shows its empty-query placeholder:
  /// the filter sheet is hosted by the per-type chip row, which does not
  /// exist until results render, so a tap there would stick the flag.
  let isFilterEnabled: Bool
  let onShowPresets: () -> Void
  let onShowFilter: () -> Void
  /// Enables the Local Library management section while in Local Mode.
  var showsLocalLibraryActions: Bool = false
  /// Library to rescan (`nil` rescans all libraries).
  var localRescanLibraryId: String? = nil

  @AppStorage("currentAccount") private var current: Current = .init()
  @State private var localImporter = LocalLibraryImporter.shared
  @State private var pendingImport: PendingImport?
  @State private var isRescanning = false

  private enum PendingImport: Identifiable {
    case books
    case folder
    var id: Self { self }
  }

  private var importerPresented: Binding<Bool> {
    Binding(
      get: { pendingImport != nil },
      set: { if !$0 { pendingImport = nil } }
    )
  }

  /// Same treatment as LayoutModeMenu: layout switches animate everywhere.
  private var animatedLayoutMode: Binding<BrowseLayoutMode> {
    Binding(
      get: { layoutMode },
      set: { newValue in
        withAnimation {
          layoutMode = newValue
        }
      }
    )
  }

  private var activeImportTypes: [UTType] {
    pendingImport == .folder ? [.folder] : LocalLibraryImporter.allowedImportContentTypes
  }

  var body: some View {
    Menu {
      #if os(iOS) || os(macOS)
        if showsLocalLibraryActions && current.isLocal {
          Button {
            deferMenuActionPresentation {
              pendingImport = .books
            }
          } label: {
            Label(String(localized: "Import Books"), systemImage: AppIcon.add)
          }
          .disabled(localImporter.isImporting)

          Button {
            deferMenuActionPresentation {
              pendingImport = .folder
            }
          } label: {
            Label(String(localized: "Add Folder Library"), systemImage: "folder.badge.plus")
          }

          Button {
            isRescanning = true
            Task {
              defer { isRescanning = false }
              let didRun: Bool
              if let localRescanLibraryId {
                didRun = await LocalLibraryReconciler.shared.rescanLibrary(
                  libraryId: localRescanLibraryId)
              } else {
                didRun = await LocalLibraryReconciler.shared.reconcileIfNeeded(force: true)
              }
              if didRun {
                ErrorManager.shared.notify(message: String(localized: "Library scan completed."))
              }
            }
          } label: {
            if isRescanning {
              Label(String(localized: "Scanning…"), systemImage: AppIcon.refresh)
            } else {
              Label(String(localized: "Rescan Library"), systemImage: AppIcon.refresh)
            }
          }
          .disabled(isRescanning)

          Divider()
        }
      #endif

      Picker(selection: animatedLayoutMode) {
        ForEach(BrowseLayoutMode.allCases) { mode in
          Label(mode.displayName, systemImage: mode.iconName).tag(mode)
        }
      } label: {
        EmptyView()
      }
      .pickerStyle(.inline)
      .labelsHidden()

      Divider()

      if showsPresets {
        Button {
          deferMenuActionPresentation { onShowPresets() }
        } label: {
          Label(String(localized: "Presets"), systemImage: "bookmark")
        }
      }
      Button {
        deferMenuActionPresentation { onShowFilter() }
      } label: {
        Label(String(localized: "Filter"), systemImage: AppIcon.filter)
      }
      .disabled(!isFilterEnabled)
    } label: {
      Image(systemName: AppIcon.more)
    }
    #if os(iOS) || os(macOS)
      .fileImporter(
        isPresented: importerPresented,
        allowedContentTypes: activeImportTypes,
        allowsMultipleSelection: pendingImport != .folder
      ) { result in
        let importedFolder = pendingImport == .folder
        pendingImport = nil
        switch result {
        case .success(let urls):
          if importedFolder {
            guard let url = urls.first else { return }
            Task {
              do {
                _ = try await LocalFolderLibraryService.addFolder(from: url)
              } catch {
                ErrorManager.shared.alert(error: error)
              }
            }
          } else {
            Task {
              await LocalLibraryImporter.shared.importFiles(from: urls)
            }
          }
        case .failure(let error):
          ErrorManager.shared.alert(error: error)
        }
      }
    #endif
  }
}
