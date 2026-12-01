#if os(iOS) || os(macOS)
  import SwiftUI

  struct EpubTocSheetView: View {
    let chapters: [WebPubLink]
    let currentLink: WebPubLink?
    let goToChapter: (WebPubLink) -> Void

    static func rowID(for link: WebPubLink, path: String) -> String {
      link.href ?? "heading:\(path)"
    }

    var body: some View {
      SheetView(title: String(localized: "title.chapters"), size: .large, applyFormStyle: true) {
        ScrollViewReader { proxy in
          List {
            ForEach(Array(chapters.enumerated()), id: \.offset) { index, link in
              EpubChapterRow(
                link: link,
                rowID: Self.rowID(for: link, path: "\(index)"),
                currentLink: currentLink,
                goToChapter: goToChapter
              )
            }
          }
          .optimizedListStyle()
          .onAppear {
            DispatchQueue.main.async {
              if let href = currentLink?.href {
                proxy.scrollTo(href, anchor: .center)
              }
            }
          }
        }
      }
      .presentationDragIndicator(.visible)
    }
  }
#endif
