//
// LocalLibraryImportButton.swift
//
//

import SwiftUI
import UniformTypeIdentifiers

/// Toolbar/action button that imports CBZ, CBR, ZIP, RAR, EPUB, and PDF files
/// into the server-less managed library.
struct LocalLibraryImportButton: View {
  var showsTitle: Bool = false

  @State private var importer = LocalLibraryImporter.shared
  @State private var showFileImporter = false

  #if os(iOS) || os(macOS)
    private var allowedTypes: [UTType] {
      let candidates: [UTType?] = [
        .pdf,
        .epub,
        .archive,
        UTType("com.kmworks.kmreader.cbz"),
        UTType("com.kmworks.kmreader.cbr"),
        UTType(filenameExtension: "cbz"),
        UTType(filenameExtension: "cbr"),
      ]
      var seen = Set<String>()
      return candidates.compactMap { $0 }.filter { seen.insert($0.identifier).inserted }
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
