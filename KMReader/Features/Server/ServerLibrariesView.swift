//
// ServerLibrariesView.swift
//
//

import SwiftUI
import UniformTypeIdentifiers

struct ServerLibrariesView: View {
  @AppStorage("isOffline") private var isOffline: Bool = false
  @AppStorage("currentAccount") private var current: Current = .init()
  @State private var libraryPendingDelete: LibrarySelection?
  @State private var deleteConfirmationText: String = ""
  @State private var showAddSheet = false
  @State private var showFolderImporter = false
  @State private var libraryToEdit: Library?
  @State private var localLibraryToEditId: String?
  @State private var libraryListRefreshTrigger = 0

  private var isDeleteAlertPresented: Binding<Bool> {
    Binding(
      get: { libraryPendingDelete != nil },
      set: {
        if !$0 {
          libraryPendingDelete = nil
          deleteConfirmationText = ""
        }
      }
    )
  }

  private var isEditSheetPresented: Binding<Bool> {
    Binding(
      get: { libraryToEdit != nil },
      set: { if !$0 { libraryToEdit = nil } }
    )
  }

  private var isLocalEditSheetPresented: Binding<Bool> {
    Binding(
      get: { localLibraryToEditId != nil },
      set: { if !$0 { localLibraryToEditId = nil } }
    )
  }

  var body: some View {
    LibraryListContent(
      selectionEnabled: false,
      alwaysRefreshMetrics: true,
      forceMetricsOnAppear: true,
      onEditLibrary: { libraryId in
        if current.isLocal {
          guard libraryId != LocalInstance.defaultLibraryId else { return }
          deferMenuActionPresentation {
            localLibraryToEditId = libraryId
          }
        } else {
          fetchAndEditLibrary(libraryId)
        }
      },
      onDeleteLibrary: { library in
        libraryPendingDelete = library
        deleteConfirmationText = ""
      },
      onRescanLibrary: current.isLocal
        ? { libraryId in
          Task {
            await LocalFolderLibraryService.rescan(libraryId: libraryId)
            refreshLibraryList()
          }
        }
        : nil,
      refreshTrigger: libraryListRefreshTrigger
    )
    .platformNavigationTitle(ServerSection.libraries.title)
    .toolbar {
      #if os(iOS) || os(macOS)
        if current.isLocal {
          ToolbarItem(placement: .primaryAction) {
            Button {
              showFolderImporter = true
            } label: {
              Image(systemName: AppIcon.addFolder)
            }
            .accessibilityLabel(String(localized: "Add Folder Library"))
            .help(String(localized: "Add Folder Library"))
          }
        }
      #endif
      if !current.isLocal, current.capabilities.canManageServer && !isOffline {
        ToolbarItem(placement: .primaryAction) {
          Button {
            showAddSheet = true
          } label: {
            Image(systemName: AppIcon.add)
          }
        }
      }
    }
    #if os(iOS) || os(macOS)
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
              refreshLibraryList()
            } catch {
              ErrorManager.shared.alert(error: error)
            }
          }
        case .failure(let error):
          ErrorManager.shared.alert(error: error)
        }
      }
    #endif
    .sheet(isPresented: $showAddSheet, onDismiss: refreshLibraryList) {
      LibraryAddSheet()
    }
    .sheet(isPresented: isEditSheetPresented, onDismiss: refreshLibraryList) {
      if let library = libraryToEdit {
        LibraryEditSheet(library: library)
      }
    }
    .sheet(isPresented: isLocalEditSheetPresented, onDismiss: refreshLibraryList) {
      if let localLibraryToEditId {
        LocalLibraryEditSheet(libraryId: localLibraryToEditId)
      }
    }
    .alert(
      current.isLocal
        ? String(localized: "Remove from KMReader")
        : String(localized: "settings.libraries.alert.title"),
      isPresented: isDeleteAlertPresented
    ) {
      if current.isLocal {
        if let libraryPendingDelete {
          Button(String(localized: "Remove"), role: .destructive) {
            removeLocalLibrary(libraryPendingDelete)
          }
          Button(String(localized: "Cancel"), role: .cancel) {}
        }
      } else if let libraryPendingDelete {
        #if os(tvOS)
          // tvOS alerts cannot host text input, so the type-to-confirm gate
          // degrades to a plain confirmation.
          Button(String(localized: "settings.libraries.alert.delete"), role: .destructive) {
            deleteConfirmedLibrary(libraryPendingDelete)
          }
          Button(String(localized: "Cancel"), role: .cancel) {}
        #else
          TextField(
            String(localized: "settings.libraries.alert.placeholder"),
            text: $deleteConfirmationText)
          Button(String(localized: "settings.libraries.alert.delete"), role: .destructive) {
            deleteConfirmedLibrary(libraryPendingDelete)
          }
          .disabled(deleteConfirmationText != libraryPendingDelete.name)
          Button(String(localized: "Cancel"), role: .cancel) {
            deleteConfirmationText = ""
          }
        #endif
      }
    } message: {
      if current.isLocal, let libraryPendingDelete {
        Text(
          String(
            localized:
              "This will remove \(libraryPendingDelete.name) and its reading progress and bookmarks from KMReader. Files in the linked folder will not be deleted."
          ))
      } else if let libraryPendingDelete {
        Text(
          deleteLibraryConfirmationMessage(for: libraryPendingDelete)
        )
      }
    }
  }

  private func fetchAndEditLibrary(_ libraryId: String) {
    Task {
      do {
        let library = try await LibraryService.getLibrary(id: libraryId)
        libraryToEdit = library
      } catch {
        ErrorManager.shared.alert(error: error)
      }
    }
  }

  private func deleteConfirmedLibrary(_ library: LibrarySelection) {
    Task {
      do {
        try await LibraryService.deleteLibrary(id: library.libraryId)
        await LibraryManager.shared.refreshLibraries()
        refreshLibraryList()
        ErrorManager.shared.notify(
          message: String(localized: "notification.library.deleted"))
      } catch {
        ErrorManager.shared.alert(error: error)
      }
      libraryPendingDelete = nil
      deleteConfirmationText = ""
    }
  }

  private func removeLocalLibrary(_ library: LibrarySelection) {
    Task {
      do {
        try await LocalFolderLibraryService.removeLibrary(libraryId: library.libraryId)
        refreshLibraryList()
      } catch {
        ErrorManager.shared.alert(error: error)
      }
      libraryPendingDelete = nil
    }
  }

  private func refreshLibraryList() {
    libraryListRefreshTrigger += 1
  }
}

private func deleteLibraryConfirmationMessage(for library: LibrarySelection) -> String {
  #if os(tvOS)
    let format = String(
      localized: "settings.libraries.alert.message.simple",
      defaultValue: "This will permanently delete %1$@ from Komga."
    )
    return String(format: format, locale: Locale.current, library.name)
  #else
    let format = String(
      localized: "settings.libraries.alert.message",
      defaultValue:
        "This will permanently delete %1$@ from Komga.\n\nTo confirm, please type the library name: %2$@"
    )
    return String(format: format, locale: Locale.current, library.name, library.name)
  #endif
}
