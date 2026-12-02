#if os(iOS)
  import UIKit
  import YueduCoreText

  @MainActor
  final class CoreTextDisplayListView: CoreTextSelectableView {
    var displayList: DisplayList? {
      didSet { setNeedsDisplay() }
    }

    override func draw(_ rect: CGRect) {
      guard let context = UIGraphicsGetCurrentContext(), let displayList else { return }
      CoreTextSelectionRenderer.draw(
        displayList,
        in: context,
        bounds: rect,
        searchRange: searchRange,
        selectionRange: selectionRange
      )
    }
  }
#endif
