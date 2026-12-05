//
// LocalLibraryImportButton.swift
//
//

import SwiftUI
import UniformTypeIdentifiers

/// Toolbar/action button that imports CBZ, CBR, ZIP, RAR, and PDF files into
/// the server-less managed library.
struct LocalLibraryImportButton: View {
  var showsTitle: Bool = false

  @State private var importer = LocalLibraryImporter.shared
  @State private var showFileImporter = false

  #if os(iOS) || os(macOS)
    private var allowedTypes: [UTType] {
      var types: [UTType] = [.pdf, .zip]
      if let cbz = UTType("com.kmworks.kmreader.cbz") {
        types.append(cbz)
      }
      if let cbr = UTType("com.kmworks.kmreader.cbr") {
        types.append(cbr)
      }
      return types
    }
  #endif

  var body: some View {
    Button {
      #if os(iOS) || os(macOS)
        showFileImporter = true
      #endif
    } label: {
      if importer.isImporting {
        ProgressView()
      } else if showsTitle {
        Label(String(localized: "Import Books"), systemImage: AppIcon.add)
          .contentShape(Rectangle())
      } else {
        Image(systemName: AppIcon.add)
      }
    }
    .disabled(importer.isImporting)
    .accessibilityLabel(String(localized: "Import Books"))
    .help(String(localized: "Import Books"))
    #if os(iOS) || os(macOS)
      .fileImporter(
        isPresented: $showFileImporter,
        allowedContentTypes: allowedTypes,
        allowsMultipleSelection: true
      ) { result in
        switch result {
        case .success(let urls):
          Task {
            await importer.importFiles(from: urls)
          }
        case .failure(let error):
          ErrorManager.shared.alert(error: error)
        }
      }
    #endif
  }
}
