#if os(iOS)
  import UIKit

  /// Observe the down event without competing with WebKit for the gesture.
  final class EpubLinkInputRecognizer: UIGestureRecognizer {
    var onPointer: ((ReaderNavigationAction) -> Void)?
    var onReturn: ((ReaderNavigationAction) -> Void)?

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent) {
      if event.allTouches?.count == 1 { onPointer?(ReaderNavigationAction()) }
      state = .failed
    }

    override func pressesBegan(_ presses: Set<UIPress>, with event: UIPressesEvent) {
      if presses.contains(where: { $0.key?.keyCode == .keyboardReturnOrEnter || $0.key?.keyCode == .keypadEnter }) {
        onReturn?(ReaderNavigationAction())
      }
      state = .failed
    }
  }
#endif
