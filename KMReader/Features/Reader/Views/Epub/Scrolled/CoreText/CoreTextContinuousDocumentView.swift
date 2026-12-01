#if os(iOS)
  import UIKit
  import YueduCoreText

  @MainActor
  final class CoreTextContinuousDocumentView: UIView {
    var document: BrowserScrollDocument? {
      didSet { setNeedsDisplay() }
    }

    var searchRange: NSRange? {
      didSet { setNeedsDisplay() }
    }

    override func draw(_ rect: CGRect) {
      guard let document, let context = UIGraphicsGetCurrentContext() else { return }
      document.items(in: rect).draw(in: context)
      if let searchRange {
        context.setFillColor(UIColor.systemYellow.withAlphaComponent(0.35).cgColor)
        for highlight in document.displayList.selectionRects(for: searchRange) { context.fill(highlight) }
      }
    }
  }
#endif
