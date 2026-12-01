#if os(iOS) || os(macOS)
  import SwiftUI

  struct EpubBookmarksSheetView: View {
    let bookmarks: [EpubBookmark]
    let currentBookmarkID: UUID?
    let goToBookmark: (EpubBookmark) -> Void
    let deleteBookmark: (EpubBookmark) -> Void

    var body: some View {
      SheetView(title: String(localized: "Bookmarks"), size: .large, applyFormStyle: true) {
        List {
          if bookmarks.isEmpty {
            Section {
              VStack(alignment: .leading, spacing: 6) {
                Label("No Bookmarks", systemImage: "bookmark.slash")
                  .font(.headline)
                Text("Bookmark a page to return to it later.")
                  .font(.footnote)
                  .foregroundStyle(.secondary)
              }
              .padding(.vertical, 8)
            }
          } else {
            ForEach(bookmarks) { bookmark in
              EpubBookmarkRow(
                bookmark: bookmark,
                isCurrent: bookmark.id == currentBookmarkID,
                goToBookmark: goToBookmark,
                deleteBookmark: deleteBookmark
              )
            }
          }
        }
        .optimizedListStyle()
      }
      .presentationDragIndicator(.visible)
    }
  }
#endif
