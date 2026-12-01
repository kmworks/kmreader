#if os(iOS) || os(macOS)
  import SwiftUI

  struct EpubChapterLabel: View {
    let link: WebPubLink
    let currentLink: WebPubLink?

    var isCurrent: Bool {
      guard let currentHref = currentLink?.href else { return false }
      return currentHref == link.href
    }

    var body: some View {
      HStack {
        Text(link.title ?? link.href ?? "")
          .foregroundStyle(isCurrent ? .secondary : .primary)
        Spacer()
        if isCurrent {
          Image(systemName: "circle.fill")
            .imageScale(.small)
            .foregroundStyle(.secondary)
        }
      }
    }
  }
#endif
