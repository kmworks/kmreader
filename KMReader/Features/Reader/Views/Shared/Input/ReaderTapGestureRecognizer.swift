#if os(iOS) || os(tvOS)
  import UIKit

  /// A single tap can remain undecided while a competing recognizer waits for a second tap.
  class ReaderTapGestureRecognizer: UITapGestureRecognizer {
    private(set) var tapInput: ReaderNavigationAction?

    func prepareTap(at touch: UITouch) {}

    final override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent) {
      if event.allTouches?.count == 1, let touch = touches.first {
        tapInput = ReaderNavigationAction()
        prepareTap(at: touch)
      } else {
        tapInput = nil
      }
      super.touchesBegan(touches, with: event)
    }

    override func pressesBegan(_ presses: Set<UIPress>, with event: UIPressesEvent) {
      tapInput = ReaderNavigationAction()
      super.pressesBegan(presses, with: event)
    }

    override func reset() {
      tapInput = nil
      super.reset()
    }
  }
#endif
