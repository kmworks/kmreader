//
// DashboardEmptyLibraryGuidanceView.swift
//
//

import SwiftUI

/// The dashboard's empty-library guidance, shown once the library list has
/// loaded empty while online (or in local mode before any books are imported).
/// Reads the scope store itself so the refreshable-carrying `DashboardView`
/// body never observes state its refresh mutates.
struct DashboardEmptyLibraryGuidanceView: View {
  let scopeStore: LibraryScopeStore
  let onCreateLibrary: () -> Void

  @AppStorage("currentAccount") private var current: Current = .init()
  @AppStorage("isOffline") private var isOffline: Bool = false

  var body: some View {
    if current.isLocal {
      if scopeStore.hasLoaded && scopeStore.libraries.allSatisfy({ ($0.booksCount ?? 0) == 0 }) {
        ContentUnavailableView {
          Label(String(localized: "No Books Yet"), systemImage: ContentIcon.book)
        } description: {
          Text(String(localized: "Import CBZ, CBR, EPUB, or PDF files from Files to start reading."))
        } actions: {
          #if os(iOS) || os(macOS)
            LocalLibraryImportButton(showsTitle: true)
              .adaptiveButtonStyle(.borderedProminent)
          #endif
        }
      }
    } else if scopeStore.hasLoaded && scopeStore.libraries.isEmpty && !isOffline {
      DashboardEmptyLibraryView(isAdmin: current.isAdmin, onCreateLibrary: onCreateLibrary)
    }
  }
}
