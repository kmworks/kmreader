#if os(iOS)
  import UIKit
  import YueduCoreText

  @MainActor
  final class CoreTextDisplayListView: UIView {
    var displayList: DisplayList? {
      didSet { setNeedsDisplay() }
    }

    var searchRange: NSRange? {
      didSet { setNeedsDisplay() }
    }

    override func draw(_ rect: CGRect) {
      guard let context = UIGraphicsGetCurrentContext() else { return }
      displayList?.draw(in: context)
      if let searchRange, let displayList {
        context.setFillColor(UIColor.systemYellow.withAlphaComponent(0.35).cgColor)
        for rect in displayList.selectionRects(for: searchRange) { context.fill(rect) }
      }
    }
  }
#endif
