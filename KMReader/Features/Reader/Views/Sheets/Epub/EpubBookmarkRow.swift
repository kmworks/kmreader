#if os(iOS) || os(macOS)
  import SwiftUI

  struct EpubBookmarkRow: View {
    let bookmark: EpubBookmark
    let isCurrent: Bool
    let goToBookmark: (EpubBookmark) -> Void
    let deleteBookmark: (EpubBookmark) -> Void

    var body: some View {
      Button {
        goToBookmark(bookmark)
      } label: {
        HStack {
          VStack(alignment: .leading, spacing: 4) {
            Text(bookmark.chapterTitle ?? bookmark.chapterHref)
            Text(bookmark.totalProgression.formatted(.percent.precision(.fractionLength(1))))
              .font(.caption)
              .foregroundStyle(.secondary)
          }
          Spacer()
          if isCurrent {
            Image(systemName: AppIcon.bookmark)
              .symbolVariant(.fill)
              .foregroundStyle(.secondary)
          }
        }
        .contentShape(Rectangle())
      }
      .adaptiveButtonStyle(.plain)
      .swipeActions(edge: .trailing, allowsFullSwipe: false) {
        Button(role: .destructive) {
          HapticFeedback.light()
          deleteBookmark(bookmark)
        } label: {
          Label("Delete", systemImage: AppIcon.delete)
        }
      }
    }
  }

#endif
