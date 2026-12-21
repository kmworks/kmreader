#if os(iOS)
  import UIKit

  /// Base surface for CoreText EPUB content that participates in the responder
  /// chain's standard edit actions (Copy, Select All, Share, Look Up).
  @MainActor
  class CoreTextSelectableView: UIView {
    weak var selectionController: CoreTextTextSelectionController?

    var searchRange: NSRange? {
      didSet { setNeedsDisplay() }
    }

    var selectionRange: NSRange? {
      didSet { setNeedsDisplay() }
    }

    override var canBecomeFirstResponder: Bool { true }

    override func didMoveToWindow() {
      super.didMoveToWindow()
      if window == nil {
        selectionController?.clearSelection()
      }
    }

    override func hitTest(_ point: CGPoint, with event: UIEvent?) -> UIView? {
      // Handles can overhang the text viewport (horizontal writing reserves no
      // vertical margin for first/last lines); keep their visible dots hittable.
      if isUserInteractionEnabled, !isHidden, alpha > 0.01,
        let handle = selectionController?.handle(at: point)
      {
        return handle
      }
      return super.hitTest(point, with: event)
    }

    override func canPerformAction(_ action: Selector, withSender sender: Any?) -> Bool {
      if let selectionController {
        switch action {
        case #selector(UIResponder.copy(_:)), #selector(UIResponder.selectAll(_:)),
          #selector(CoreTextSelectableView.share(_:)), #selector(CoreTextSelectableView.lookup(_:)):
          return selectionController.canPerformSelectionAction(action)
        default:
          break
        }
      }
      return super.canPerformAction(action, withSender: sender)
    }

    override func copy(_ sender: Any?) {
      selectionController?.copySelection()
    }

    override func selectAll(_ sender: Any?) {
      selectionController?.selectAll()
    }

    @objc func share(_ sender: Any?) {
      selectionController?.shareSelection()
    }

    @objc func lookup(_ sender: Any?) {
      selectionController?.lookUpSelection()
    }

    override func pressesBegan(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
      if presses.contains(where: { $0.key?.keyCode == .keyboardEscape }) {
        selectionController?.clearSelection()
        return
      }
      super.pressesBegan(presses, with: event)
    }
  }
#endif
