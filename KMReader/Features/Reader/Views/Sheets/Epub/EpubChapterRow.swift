#if os(iOS) || os(macOS)
  import SwiftUI

  struct EpubChapterRow: View {
    let link: WebPubLink
    let rowID: String
    let currentLink: WebPubLink?
    let goToChapter: (WebPubLink) -> Void

    @State private var isExpanded: Bool = false

    init(link: WebPubLink, rowID: String, currentLink: WebPubLink?, goToChapter: @escaping (WebPubLink) -> Void) {
      self.link = link
      self.rowID = rowID
      self.currentLink = currentLink
      self.goToChapter = goToChapter

      // Initialize isExpanded based on whether this group contains the current link
      if let children = link.children, !children.isEmpty, let currentHref = currentLink?.href {
        _isExpanded = State(initialValue: Self.containsLink(currentHref, in: children))
      }
    }

    var body: some View {
      if let children = link.children, !children.isEmpty {
        DisclosureGroup(isExpanded: $isExpanded) {
          ForEach(Array(children.enumerated()), id: \.offset) { index, child in
            EpubChapterRow(
              link: child,
              rowID: EpubTocSheetView.rowID(for: child, path: "\(rowID)/\(index)"),
              currentLink: currentLink,
              goToChapter: goToChapter
            )
          }
        } label: {
          Button {
            goToChapter(link)
          } label: {
            EpubChapterLabel(link: link, currentLink: currentLink)
              .contentShape(Rectangle())
          }
          .adaptiveButtonStyle(.plain)
        }
        .id(rowID)
      } else {
        Button {
          goToChapter(link)
        } label: {
          EpubChapterLabel(link: link, currentLink: currentLink)
            .contentShape(Rectangle())
        }
        .adaptiveButtonStyle(.plain)
        .id(rowID)
      }
    }

    private static func containsLink(_ href: String, in links: [WebPubLink]) -> Bool {
      for link in links {
        if link.href == href {
          return true
        }
        if let children = link.children, containsLink(href, in: children) {
          return true
        }
      }
      return false
    }
  }

#endif
