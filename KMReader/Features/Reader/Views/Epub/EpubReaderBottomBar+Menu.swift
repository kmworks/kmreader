//
// EpubReaderBottomBar+Menu.swift
//
//

#if os(iOS)
  import SwiftUI

  extension EpubReaderBottomBar {
    @ViewBuilder
    func menuContent() -> some View {
      ControlGroup {
        Button {
          deferMenuActionPresentation { showingThemeSheet = true }
        } label: {
          Label(String(localized: "Theme"), systemImage: "textformat")
        }

        Button {
          deferMenuActionPresentation { showingChapterSheet = true }
        } label: {
          Label(String(localized: "Contents"), systemImage: "list.bullet")
        }
        .disabled(viewModel.tableOfContents.isEmpty)

        Button {
          deferMenuActionPresentation { showingSearchSheet = true }
        } label: {
          Label(String(localized: "Search"), systemImage: AppIcon.search)
        }
      }

      if !viewModel.incognito {
        Button {
          deferMenuActionPresentation { showingBookmarksSheet = true }
        } label: {
          Label(String(localized: "Bookmarks"), systemImage: AppIcon.bookmark)
        }
      }

      Button {
        deferMenuActionPresentation { showingSettingsSheet = true }
      } label: {
        Label(String(localized: "Settings"), systemImage: AppIcon.settings)
      }

      Button {
        deferMenuActionPresentation { showingDetailSheet = true }
      } label: {
        Label(String(localized: "Book Info"), systemImage: AppIcon.details)
      }
    }
  }
#endif
