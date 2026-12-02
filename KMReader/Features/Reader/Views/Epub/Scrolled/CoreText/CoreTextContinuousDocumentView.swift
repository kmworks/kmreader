#if os(iOS)
  import UIKit
  import YueduCoreText

  @MainActor
  final class CoreTextContinuousDocumentView: CoreTextSelectableView {
    var document: BrowserScrollDocument? {
      didSet { setNeedsDisplay() }
    }

    override func draw(_ rect: CGRect) {
      guard let document, let context = UIGraphicsGetCurrentContext() else { return }
      guard searchRange != nil || selectionRange != nil else {
        document.items(in: rect).draw(in: context)
        return
      }
      let visibleItems = document.displayList.items.filter { item in
        switch item {
        case .text(let item): return item.rect.rawValue.intersects(rect)
        case .fill(let item): return item.rect.rawValue.intersects(rect)
        case .image(let item): return (item.tiling?.clip ?? item.rect.rawValue).intersects(rect)
        }
      }
      CoreTextSelectionRenderer.draw(
        DisplayList(items: visibleItems),
        in: context,
        bounds: rect,
        searchRange: searchRange,
        selectionRange: selectionRange
      )
    }
  }
#endif
