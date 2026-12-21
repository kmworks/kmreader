#if os(iOS)
  import UIKit

  /// Container that still hit-tests interactive subviews outside its bounds
  /// (such as CoreText selection handles overhanging the text viewport), while
  /// letting empty out-of-bounds touches fall through to the host.
  @MainActor
  final class OverflowHitForwardingView: UIView {
    override func hitTest(_ point: CGPoint, with event: UIEvent?) -> UIView? {
      if let hit = super.hitTest(point, with: event) {
        return hit
      }
      guard isUserInteractionEnabled, !isHidden, alpha > 0.01 else { return nil }
      for subview in subviews.reversed() {
        let converted = subview.convert(point, from: self)
        if let hit = subview.hitTest(converted, with: event) {
          return hit
        }
      }
      return nil
    }
  }
#endif
