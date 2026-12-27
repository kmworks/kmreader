#if os(macOS)
  import AppKit

  /// AppKit brackets trackpad gestures but may send just a move for a mouse wheel.
  @MainActor
  final class ReaderScrollInput: NSObject {
    enum Completion {
      case gesture
      case discrete
    }

    private(set) var action: ReaderNavigationAction?
    var onStart: ((ReaderNavigationAction) -> Void)?
    var onMove: ((ReaderNavigationAction) -> Void)?
    var onEnd: ((ReaderNavigationAction, Completion) -> Void)?

    func observe(_ view: NSScrollView) {
      let center = NotificationCenter.default
      center.removeObserver(self)
      action = nil
      center.addObserver(
        self, selector: #selector(begin), name: NSScrollView.willStartLiveScrollNotification, object: view)
      center.addObserver(self, selector: #selector(move), name: NSScrollView.didLiveScrollNotification, object: view)
      center.addObserver(self, selector: #selector(end), name: NSScrollView.didEndLiveScrollNotification, object: view)
    }

    @objc private func begin() {
      let input = ReaderNavigationAction()
      action = input
      onStart?(input)
    }

    @objc private func move() {
      if let action {
        onMove?(action)
      } else {
        begin()
        if let action { onMove?(action) }
        finish(.discrete)
      }
    }

    @objc private func end() { finish(.gesture) }

    private func finish(_ completion: Completion) {
      guard let action else { return }
      self.action = nil
      onEnd?(action, completion)
    }
  }
#endif
