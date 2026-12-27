#if os(macOS)
  import AppKit

  final class ReaderClickGestureRecognizer: NSClickGestureRecognizer {
    var onPress: ((ReaderNavigationAction, NSEvent) -> Void)?
    private(set) var input: ReaderNavigationAction?

    override func mouseDown(with event: NSEvent) {
      let press = ReaderNavigationAction()
      input = press
      onPress?(press, event)
      super.mouseDown(with: event)
    }

    override func shouldRequireFailure(of otherGestureRecognizer: NSGestureRecognizer) -> Bool {
      if let click = otherGestureRecognizer as? NSClickGestureRecognizer,
        click.view === view, click.numberOfClicksRequired > 1
      {
        return true
      }
      return super.shouldRequireFailure(of: otherGestureRecognizer)
    }

    override func reset() {
      input = nil
      super.reset()
    }
  }
#endif
