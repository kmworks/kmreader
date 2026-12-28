#if os(iOS)
  import UIKit

  /// Observe dispatch before WebKit's recognizers can forward the event to the document.
  final class EpubInputRecognizer: UIGestureRecognizer, UIGestureRecognizerDelegate {
    var onPointer: ((ReaderNavigationAction) -> Void)?
    var onKey: ((ReaderNavigationAction) -> Void)?

    override init(target: Any?, action: Selector?) {
      super.init(target: target, action: action)
      delegate = self
    }

    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldReceive event: UIEvent) -> Bool {
      if event.type == .touches, event.allTouches?.count == 1 {
        onPointer?(ReaderNavigationAction())
      } else if let event = event as? UIPressesEvent, event.allPresses.contains(where: { $0.key != nil }) {
        onKey?(ReaderNavigationAction())
      }
      return false
    }
  }
#endif
