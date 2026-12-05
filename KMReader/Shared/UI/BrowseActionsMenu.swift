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
  @State private var showBookImporter = false
  @State private var showFolderImporter = false
  @State private var isRescanning = false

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

  private var bookImportTypes: [UTType] {
    var types: [UTType] = [.pdf, .epub, .archive]
    for identifier in ["com.kmworks.kmreader.cbz", "com.kmworks.kmreader.cbr", "com.rarlab.rar-archive"] {
      if let type = UTType(identifier) {
        types.append(type)
      }
    }
    return types
  }

  var body: some View {
    Menu {
      if showsLocalLibraryActions && current.isLocal {
        Button {
          deferMenuActionPresentation {
            showBookImporter = true
          }
        } label: {
          Label(String(localized: "Import Books"), systemImage: AppIcon.add)
        }

        #if os(iOS) || os(macOS)
          Button {
            deferMenuActionPresentation {
              showFolderImporter = true
            }
          } label: {
            Label(String(localized: "Add Folder Library"), systemImage: "folder.badge.plus")
          }
        #endif

        Button {
          isRescanning = true
          Task {
            defer { isRescanning = false }
            if let localRescanLibraryId {
              await LocalFolderLibraryService.rescan(libraryId: localRescanLibraryId)
            } else {
              await LocalLibraryReconciler.shared.reconcileIfNeeded(force: true)
            }
            ErrorManager.shared.notify(message: String(localized: "Library scan completed."))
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
        isPresented: $showBookImporter,
        allowedContentTypes: bookImportTypes,
        allowsMultipleSelection: true
      ) { result in
        switch result {
        case .success(let urls):
          Task {
            await LocalLibraryImporter.shared.importFiles(from: urls)
          }
        case .failure(let error):
          ErrorManager.shared.alert(error: error)
        }
      }
      .fileImporter(
        isPresented: $showFolderImporter,
        allowedContentTypes: [.folder],
        allowsMultipleSelection: false
      ) { result in
        switch result {
        case .success(let urls):
          guard let url = urls.first else { return }
          Task {
            do {
              _ = try await LocalFolderLibraryService.addFolder(from: url)
            } catch {
              ErrorManager.shared.alert(error: error)
            }
          }
        case .failure(let error):
          ErrorManager.shared.alert(error: error)
        }
      }
    #endif
  }
}
