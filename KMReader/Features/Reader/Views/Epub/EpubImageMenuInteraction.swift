#if os(iOS)
  import UIKit

  /// Owns the native long-press image menu for one EPUB engine host.
  ///
  /// CoreText hosts hit-test synchronously through `hitTest`; WebKit hosts start
  /// `prefetch(at:)` from `WebPubTapGestureRecognizer.onTouchBegan` so the DOM
  /// answer is ready before the long-press threshold. Returning `nil` off-image
  /// leaves taps (including slow presses) and pans untouched, and recognizing on
  /// an image cancels the underlying web touch so linked plates do not navigate.
  @MainActor
  final class EpubImageMenuInteraction: NSObject {
    /// Synchronous hit test in `hostView` coordinates (CoreText).
    var hitTest: ((CGPoint) -> EpubImageHit?)?
    /// Asynchronous hit test prefetched at touch-down (WebKit).
    var prefetchHit: ((CGPoint, @escaping (EpubImageHit?) -> Void) -> Void)?
    /// Content view whose coordinate space owns `EpubImageHit.rect`.
    var previewView: (() -> UIView?)?
    var onViewImage: ((EpubImageTarget) -> Void)?
    var onMenuPresentationChanged: ((Bool) -> Void)?

    private(set) var isPresentingMenu = false
    private lazy var interaction = UIContextMenuInteraction(delegate: self)
    private var prefetchedHit: EpubImageHit?
    private var prefetchToken = UUID()
    private var activeHit: EpubImageHit?
    private var pendingAction: (() -> Void)?

    init(hostView: UIView) {
      super.init()
      hostView.addInteraction(interaction)
    }

    func dismissMenu() {
      prefetchToken = UUID()
      prefetchedHit = nil
      pendingAction = nil
      interaction.dismissMenu()
    }

    /// Starts resolving the image for a new touch sequence, replacing any prior hit.
    func prefetch(at point: CGPoint) {
      let token = UUID()
      prefetchToken = token
      prefetchedHit = nil
      guard let prefetchHit else { return }
      prefetchHit(point) { [weak self] hit in
        guard let self, self.prefetchToken == token else { return }
        self.prefetchedHit = hit
      }
    }

    private func resolvedHit(at location: CGPoint) -> EpubImageHit? {
      if let hitTest {
        return hitTest(location)
      }
      guard let prefetchedHit else { return nil }
      // Allow slight finger drift between touch-down and the long-press threshold.
      let hitRect = prefetchedHit.rect
      guard hitRect.isEmpty || hitRect.insetBy(dx: -12, dy: -12).contains(location) else { return nil }
      return prefetchedHit
    }

    private func makePreview() -> UITargetedPreview? {
      guard let activeHit, let previewView = previewView?(), previewView.window != nil else { return nil }
      let rect = activeHit.rect.intersection(previewView.bounds)
      guard !rect.isEmpty else { return nil }
      let parameters = UIPreviewParameters()
      parameters.backgroundColor = .clear
      parameters.visiblePath = UIBezierPath(rect: rect)
      return UITargetedPreview(view: previewView, parameters: parameters)
    }

    private func makeMenu(for hit: EpubImageHit) -> UIMenu {
      let target = hit.target
      let viewAction = UIAction(
        title: String(localized: "View Image"),
        image: UIImage(systemName: "arrow.up.left.and.arrow.down.right")
      ) { [weak self] _ in
        self?.schedule { [weak self] in self?.onViewImage?(target) }
      }
      let saveAction = UIAction(
        title: String(localized: "Save Image"),
        image: UIImage(systemName: "square.and.arrow.down")
      ) { [weak self] _ in
        self?.schedule { Task { await Self.saveImage(target) } }
      }
      let shareAction = UIAction(
        title: String(localized: "Share"),
        image: UIImage(systemName: AppIcon.share)
      ) { [weak self] _ in
        self?.schedule { ShareHelper.share(items: [target.fileURL]) }
      }
      return UIMenu(children: [viewAction, saveAction, shareAction])
    }

    /// Defers action work until the context menu's dismissal transition has
    /// finished and UIKit has torn down its presentation controller; presenting
    /// a share sheet or system permission alert mid-dismissal is dropped.
    private func schedule(_ action: @escaping @MainActor () -> Void) {
      pendingAction = action
      runPendingActionIfReady()
    }

    private func runPendingActionIfReady() {
      guard !isPresentingMenu, let pendingAction else { return }
      self.pendingAction = nil
      Task { @MainActor in pendingAction() }
    }

    private static func saveImage(_ target: EpubImageTarget) async {
      do {
        try await EpubImageSaver.saveToPhotos(target)
        HapticFeedback.light()
        ErrorManager.shared.notify(message: String(localized: "Image saved to Photos"))
      } catch {
        AppLogger(.reader).error("Failed to save EPUB image: \(error.localizedDescription)")
        ErrorManager.shared.notify(message: error.localizedDescription)
      }
    }

    private func finishDismissingMenu() {
      guard isPresentingMenu else { return }
      isPresentingMenu = false
      activeHit = nil
      prefetchedHit = nil
      onMenuPresentationChanged?(false)
      runPendingActionIfReady()
    }
  }

  extension EpubImageMenuInteraction: UIContextMenuInteractionDelegate {
    func contextMenuInteraction(
      _ interaction: UIContextMenuInteraction,
      configurationForMenuAtLocation location: CGPoint
    ) -> UIContextMenuConfiguration? {
      guard let hit = resolvedHit(at: location) else {
        activeHit = nil
        return nil
      }
      activeHit = hit
      return UIContextMenuConfiguration(identifier: nil, previewProvider: nil) { [weak self] _ in
        self?.makeMenu(for: hit)
      }
    }

    func contextMenuInteraction(
      _ interaction: UIContextMenuInteraction,
      previewForHighlightingMenuWithConfiguration configuration: UIContextMenuConfiguration
    ) -> UITargetedPreview? {
      makePreview()
    }

    func contextMenuInteraction(
      _ interaction: UIContextMenuInteraction,
      previewForDismissingMenuWithConfiguration configuration: UIContextMenuConfiguration
    ) -> UITargetedPreview? {
      makePreview()
    }

    func contextMenuInteraction(
      _ interaction: UIContextMenuInteraction,
      willDisplayMenuFor configuration: UIContextMenuConfiguration,
      animator: UIContextMenuInteractionAnimating?
    ) {
      guard !isPresentingMenu else { return }
      pendingAction = nil
      isPresentingMenu = true
      onMenuPresentationChanged?(true)
    }

    func contextMenuInteraction(
      _ interaction: UIContextMenuInteraction,
      willEndFor configuration: UIContextMenuConfiguration,
      animator: UIContextMenuInteractionAnimating?
    ) {
      // The touch that dismisses the menu can otherwise reach the reader and turn
      // the page underneath; hold suppression until the dismissal animation ends.
      guard let animator else {
        finishDismissingMenu()
        return
      }
      animator.addCompletion { [weak self] in
        self?.finishDismissingMenu()
      }
    }
  }
#endif
