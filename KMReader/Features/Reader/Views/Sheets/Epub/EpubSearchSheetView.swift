#if os(iOS) || os(macOS)
  import SwiftUI

  struct EpubSearchSheetView: View {
    @Bindable var model: EpubSearchModel
    let chapters: [EpubSearchChapter]
    let onSelect: (EpubSearchResult) -> Void

    var body: some View {
      SheetView(title: String(localized: "Search in Book"), size: .large, applyFormStyle: true) {
        List {
          if model.hasUnavailableChapters {
            Text("Some chapters could not be searched.")
              .foregroundStyle(.secondary)
          }
          if !model.query.isEmpty {
            HStack {
              Text("\(model.results.count) results")
                .foregroundStyle(.secondary)
              Spacer()
              if model.isSearching { ProgressView() }
            }
          }
          ForEach(model.results) { result in
            Button {
              onSelect(result)
            } label: {
              VStack(alignment: .leading, spacing: 6) {
                Text(result.chapterTitle)
                  .font(.caption)
                  .foregroundStyle(.secondary)
                (Text(result.before) + Text(result.match).bold() + Text(result.after))
                  .font(.body)
              }
              .frame(maxWidth: .infinity, alignment: .leading)
              .contentShape(Rectangle())
            }
            .adaptiveButtonStyle(.plain)
          }
        }
        .optimizedListStyle()
        .searchable(text: $model.query, prompt: Text("Search in Book"))
        .overlay {
          if model.results.isEmpty && !model.isSearching && !model.query.isEmpty && !model.hasUnavailableChapters {
            ContentUnavailableView.search(text: model.query)
          }
        }
        .task(id: model.query) { await model.search(chapters: chapters) }
      }
    }
  }
#endif
