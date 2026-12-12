//
// LocalLibraryEditSheet.swift
//
//

import SwiftUI

struct LocalLibraryEditSheet: View {
  let libraryId: String
  @Environment(\.dismiss) private var dismiss
  @State private var name = ""
  @State private var oneshotsDirectory = ""
  @State private var isLoaded = false
  @State private var isSaving = false

  private var canSave: Bool {
    isLoaded && !isSaving && !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
  }

  var body: some View {
    SheetView(
      title: String(localized: "library.edit.title", defaultValue: "Edit Library"),
      size: .medium,
      applyFormStyle: true
    ) {
      Form {
        Section {
          TextField(String(localized: "Name"), text: $name)
        }

        Section(
          header: Text(String(localized: "library.add.section.scanner", defaultValue: "Scanner")),
          footer: Text(
            String(
              localized: "localLibrary.oneshotsDirectory.footer",
              defaultValue:
                "Books in any folder whose path contains this text are imported as individual oneshots. Prefix with / to match the start of a folder name."
            )
          )
        ) {
          TextField(
            String(localized: "library.add.field.oneshotsDirectory", defaultValue: "Oneshots directory"),
            text: $oneshotsDirectory
          )
        }
      }
      .task {
        loadLibrary()
      }
    } controls: {
      Button(action: saveLibrary) {
        if isSaving {
          LoadingIcon()
        } else {
          Label(String(localized: "Save"), systemImage: AppIcon.confirm)
        }
      }
      .disabled(!canSave)
    }
  }

  private func loadLibrary() {
    guard !isLoaded else { return }
    Task {
      let database = try? await DatabaseOperator.database()
      let instanceId = LocalInstance.instanceId
      if let library = await database?.fetchLocalLibraryRecord(
        instanceId: instanceId, libraryId: libraryId),
        let source = await database?.fetchLocalSource(
          instanceId: instanceId, libraryId: libraryId)
      {
        name = library.name
        oneshotsDirectory = source.oneshotsDirectory ?? ""
        isLoaded = true
      }
    }
  }

  private func saveLibrary() {
    isSaving = true
    Task {
      do {
        try await LocalFolderLibraryService.updateLibrary(
          libraryId: libraryId,
          name: name,
          oneshotsDirectory: oneshotsDirectory
        )
        ErrorManager.shared.notify(
          message: String(
            localized: "notification.library.updated", defaultValue: "Library updated")
        )
        dismiss()
      } catch {
        ErrorManager.shared.alert(error: error)
      }
      isSaving = false
    }
  }
}
