#if os(iOS)
  import UIKit

  @MainActor
  enum ReadingPlaceRestoration {
    /// The preserved place resolved to this page in the current layout.
    case restored(Int)
    /// Pagination is in flight and will resolve the preserved place (or `fallbackPage`).
    case pending
    /// The preserved place has no anchor in this layout.
    case unresolved
  }

  protocol EpubPageRenderer: AnyObject {
    var contentView: UIView { get }
    var isContentLoaded: Bool { get }
    var layoutGeneration: Int { get }
    var refreshesWhenAppearingWithSameGeometry: Bool { get }
    var reloadsOnAppearanceChange: Bool { get }
    var forcesReloadWhenEnsured: Bool { get }

    func install(in container: UIView)
    func configure(_ configuration: EpubChapterConfiguration)
    func applyTheme(_ theme: ReaderTheme)
    func loadIfNeeded(force: Bool)
    func prepareNavigation()
    func applyPagination(scrollToPage pageIndex: Int)
    func scrollToPage(_ pageIndex: Int, completion: (() -> Void)?)
    func scrollToPageAndSettle(_ pageIndex: Int, completion: @escaping () -> Void)
    func scrollToAnchor(_ anchor: EpubContentAnchor, completion: @escaping (Int?) -> Void)
    /// Keeps the committed reading place untouched while an interactive turn previews
    /// another page; `releaseReadingPlace(capturing:)` adopts the shown page on commit
    /// and keeps the preserved place on cancel.
    func holdReadingPlace()
    func releaseReadingPlace(capturing: Bool)
    /// Resolves the preserved reading place against the current layout without touching
    /// host state, superseding any in-flight pagination with `fallbackPage`.
    func restoreReadingPlace(fallbackPage: Int, completion: @escaping (ReadingPlaceRestoration) -> Void)
    func handleLinkTap(at point: CGPoint, in hostView: UIView, input: ReaderNavigationAction) -> Bool
    func requestImageTarget(at point: CGPoint, in hostView: UIView, completion: @escaping (EpubImageTarget?) -> Void)
    var textSelectionHandlePans: [UIPanGestureRecognizer] { get }
    var isTextSelectionGestureActive: Bool { get }
    func noteTextSelectionTouchBegan(at point: CGPoint, in hostView: UIView)
    func canBeginTextSelection(at point: CGPoint, in hostView: UIView) -> Bool
    func beginTextSelection(at point: CGPoint, in hostView: UIView) -> Bool
    func updateTextSelection(at point: CGPoint, in hostView: UIView)
    func endTextSelectionGesture()
    func handleTextSelectionTap(at point: CGPoint, in hostView: UIView) -> Bool
    func clearTextSelection()
    func prepareForSnapshot()
  }

  extension EpubPageRenderer {
    func scrollToAnchor(_ anchor: EpubContentAnchor, completion: @escaping (Int?) -> Void) {
      completion(nil)
    }

    func requestImageTarget(
      at point: CGPoint, in hostView: UIView, completion: @escaping (EpubImageTarget?) -> Void
    ) {
      completion(nil)
    }

    var textSelectionHandlePans: [UIPanGestureRecognizer] { [] }
    var isTextSelectionGestureActive: Bool { false }
    func noteTextSelectionTouchBegan(at point: CGPoint, in hostView: UIView) {}
    func canBeginTextSelection(at point: CGPoint, in hostView: UIView) -> Bool { false }
    func beginTextSelection(at point: CGPoint, in hostView: UIView) -> Bool { false }
    func updateTextSelection(at point: CGPoint, in hostView: UIView) {}
    func endTextSelectionGesture() {}
    func handleTextSelectionTap(at point: CGPoint, in hostView: UIView) -> Bool { false }
    func clearTextSelection() {}
  }
#endif
