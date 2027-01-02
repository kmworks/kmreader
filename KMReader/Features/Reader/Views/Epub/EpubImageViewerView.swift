#if os(iOS)
  import ImageIO
  import SwiftUI
  import UIKit

  /// Full-screen viewer for a long-pressed EPUB image.
  ///
  /// Paged EPUB has no pinch zoom of its own (the injected viewport pins
  /// `maximum-scale=1`), so this viewer carries the zoom: pinch up to 5x,
  /// double-tap toggles 2.5x about the tapped point, drag pans while zoomed,
  /// single tap toggles the chrome, and a vertical pull at fit-screen dismisses.
  /// The top bar mirrors the EPUB reader (Close leading, Share trailing); Share
  /// exports the untouched resource file through the system sheet, which saves
  /// to Photos or Files, including vector plates ImageIO cannot decode.
  struct EpubImageViewerView: View {
    let target: EpubImageTarget
    let onDismiss: () -> Void

    @State private var image: UIImage?
    @State private var loadFailed = false
    @State private var showControls = true
    @State private var isZoomed = false
    @State private var dragOffset: CGFloat = 0

    /// Bounds the decoded long edge so a very large plate cannot exhaust memory.
    nonisolated private static let maxPixelSize = 4096

    var body: some View {
      GeometryReader { proxy in
        let dragAmount = abs(dragOffset)
        let backgroundOpacity = max(0, 1 - dragAmount / 80)
        let controlsDragOpacity = max(0, 1 - dragAmount / 50)
        let hiddenTopOffset = -(proxy.safeAreaInsets.top + 80)

        ZStack {
          Color.black
            .opacity(backgroundOpacity)
            .ignoresSafeArea()

          content
            .offset(y: dragOffset)

          VStack {
            HStack(spacing: 12) {
              Button(action: onDismiss) {
                EpubReaderControlGlyph(systemName: AppIcon.close)
                  .contentShape(Circle())
              }
              .controlSize(.regular)
              .buttonBorderShape(.circle)
              .readerControlButtonStyle()
              .accessibilityLabel(Text("Close"))

              Spacer()

              Button {
                ShareHelper.share(items: [target.fileURL])
              } label: {
                EpubReaderControlGlyph(systemName: AppIcon.share)
                  .contentShape(Circle())
              }
              .controlSize(.regular)
              .buttonBorderShape(.circle)
              .readerControlButtonStyle()
              .accessibilityLabel(Text("Share"))
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 10)
            Spacer()
          }
          .padding(.top, proxy.safeAreaInsets.top)
          .padding(.leading, proxy.safeAreaInsets.leading)
          .padding(.trailing, proxy.safeAreaInsets.trailing)
          .offset(y: showControls ? 0 : hiddenTopOffset)
          .opacity(showControls ? controlsDragOpacity : 0)
          .allowsHitTesting(showControls)
          .accessibilityHidden(!showControls)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .ignoresSafeArea()
        .accessibilityAction(.magicTap, toggleControls)
      }
      .task(id: target.id) {
        await loadImage()
      }
    }

    @ViewBuilder
    private var content: some View {
      if let image {
        ZoomableImageView(
          image: image,
          alt: target.alt,
          onSingleTap: toggleControls,
          onZoomStateChange: { zoomed in
            isZoomed = zoomed
            if zoomed, dragOffset != 0 { dragOffset = 0 }
          },
          onPullChanged: { translationY in
            guard !isZoomed else { return }
            dragOffset = translationY
          },
          onPullEnded: { translationY, velocityY, height in
            settlePull(translationY: translationY, velocityY: velocityY, height: height)
          }
        )
      } else if loadFailed {
        VStack(spacing: 12) {
          Image(systemName: AppIcon.loadError)
            .font(.title2)
          Text("Couldn't open this image")
        }
        .foregroundStyle(.white)
      } else {
        ProgressView()
          .tint(.white)
      }
    }

    private func toggleControls() {
      withAnimation(.appSpring) {
        showControls.toggle()
      }
    }

    /// Settles a fit-screen vertical pull reported by the scroll view's own pan
    /// recognizer: past a quarter screen (or half with fling) dismisses, else springs back.
    private func settlePull(translationY: CGFloat, velocityY: CGFloat, height: CGFloat) {
      guard !isZoomed, height > 0 else {
        withAnimation(.appSpring) { dragOffset = 0 }
        return
      }
      let predicted = translationY + velocityY * 0.2
      if abs(translationY) > height / 4 || abs(predicted) > height / 2 {
        let destination = predicted >= 0 ? height : -height
        withAnimation(.appCurve(0.2), completionCriteria: .logicallyComplete) {
          dragOffset = destination
        } completion: {
          onDismiss()
        }
      } else {
        withAnimation(.appSpring) {
          dragOffset = 0
        }
      }
    }

    private func loadImage() async {
      image = nil
      loadFailed = false
      let fileURL = target.fileURL
      let decoded = await Task.detached(priority: .userInitiated) {
        Self.decodeCGImage(at: fileURL)
      }.value
      guard !Task.isCancelled else { return }
      if let decoded {
        image = UIImage(cgImage: decoded)
      } else {
        loadFailed = true
      }
    }

    /// Decodes off the main actor at a bounded size. ImageIO has no vector decoder,
    /// so an SVG fails here and the viewer says so; Share still exports its bytes.
    nonisolated private static func decodeCGImage(at url: URL) -> CGImage? {
      let options: [CFString: Any] = [kCGImageSourceShouldCache: false]
      guard let source = CGImageSourceCreateWithURL(url as CFURL, options as CFDictionary) else { return nil }
      let thumbnailOptions: [CFString: Any] = [
        kCGImageSourceCreateThumbnailFromImageAlways: true,
        kCGImageSourceCreateThumbnailWithTransform: true,
        kCGImageSourceThumbnailMaxPixelSize: maxPixelSize,
        kCGImageSourceShouldCacheImmediately: true,
      ]
      return CGImageSourceCreateThumbnailAtIndex(source, 0, thumbnailOptions as CFDictionary)
    }
  }

  private final class ZoomScrollView: UIScrollView {
    var onLayout: ((UIScrollView) -> Void)?

    override func layoutSubviews() {
      super.layoutSubviews()
      onLayout?(self)
    }
  }

  private struct ZoomableImageView: UIViewRepresentable {
    let image: UIImage
    let alt: String
    let onSingleTap: () -> Void
    let onZoomStateChange: (Bool) -> Void
    let onPullChanged: (CGFloat) -> Void
    let onPullEnded: (CGFloat, CGFloat, CGFloat) -> Void

    func makeCoordinator() -> Coordinator {
      Coordinator(
        onSingleTap: onSingleTap,
        onZoomStateChange: onZoomStateChange,
        onPullChanged: onPullChanged,
        onPullEnded: onPullEnded
      )
    }

    func makeUIView(context: Context) -> UIScrollView {
      let scrollView = ZoomScrollView()
      scrollView.delegate = context.coordinator
      scrollView.showsHorizontalScrollIndicator = false
      scrollView.showsVerticalScrollIndicator = false
      scrollView.contentInsetAdjustmentBehavior = .never
      scrollView.backgroundColor = .clear
      // No rubber-banding at fit-screen: a dedicated simultaneous pan recognizer
      // drives pull-to-dismiss while UIScrollView keeps pinch-to-zoom enabled.
      scrollView.bounces = false
      scrollView.alwaysBounceVertical = false
      scrollView.alwaysBounceHorizontal = false
      let pullPan = UIPanGestureRecognizer(
        target: context.coordinator, action: #selector(Coordinator.handlePullPan(_:)))
      pullPan.delegate = context.coordinator
      scrollView.addGestureRecognizer(pullPan)
      context.coordinator.pullPanRecognizer = pullPan
      scrollView.onLayout = { [weak coordinator = context.coordinator] scrollView in
        coordinator?.updateZoomScaleIfNeeded(in: scrollView)
      }

      let imageView = UIImageView(image: image)
      imageView.contentMode = .scaleAspectFit
      imageView.clipsToBounds = true
      imageView.isAccessibilityElement = true
      imageView.accessibilityLabel = alt.isEmpty ? String(localized: "Image") : alt
      imageView.frame = CGRect(origin: .zero, size: image.size)
      scrollView.addSubview(imageView)
      scrollView.contentSize = image.size
      context.coordinator.imageView = imageView

      let doubleTap = UITapGestureRecognizer(
        target: context.coordinator, action: #selector(Coordinator.handleDoubleTap(_:)))
      doubleTap.numberOfTapsRequired = 2
      scrollView.addGestureRecognizer(doubleTap)

      let singleTap = UITapGestureRecognizer(
        target: context.coordinator, action: #selector(Coordinator.handleSingleTap(_:)))
      singleTap.require(toFail: doubleTap)
      scrollView.addGestureRecognizer(singleTap)

      return scrollView
    }

    func updateUIView(_ scrollView: UIScrollView, context: Context) {
      context.coordinator.onSingleTap = onSingleTap
      context.coordinator.onZoomStateChange = onZoomStateChange
      context.coordinator.onPullChanged = onPullChanged
      context.coordinator.onPullEnded = onPullEnded
      context.coordinator.updateZoomScaleIfNeeded(in: scrollView)
    }

    final class Coordinator: NSObject, UIScrollViewDelegate, UIGestureRecognizerDelegate {
      var onSingleTap: () -> Void
      var onZoomStateChange: (Bool) -> Void
      var onPullChanged: (CGFloat) -> Void
      var onPullEnded: (CGFloat, CGFloat, CGFloat) -> Void
      weak var imageView: UIImageView?
      weak var pullPanRecognizer: UIPanGestureRecognizer?
      private var lastBoundsSize: CGSize = .zero
      private var lastMinScale: CGFloat = 1
      private var lastIsZoomed = false

      init(
        onSingleTap: @escaping () -> Void,
        onZoomStateChange: @escaping (Bool) -> Void,
        onPullChanged: @escaping (CGFloat) -> Void,
        onPullEnded: @escaping (CGFloat, CGFloat, CGFloat) -> Void
      ) {
        self.onSingleTap = onSingleTap
        self.onZoomStateChange = onZoomStateChange
        self.onPullChanged = onPullChanged
        self.onPullEnded = onPullEnded
      }

      func viewForZooming(in scrollView: UIScrollView) -> UIView? {
        imageView
      }

      func scrollViewDidZoom(_ scrollView: UIScrollView) {
        centerContent(in: scrollView)
        let isZoomed = scrollView.zoomScale > scrollView.minimumZoomScale + 0.01
        guard isZoomed != lastIsZoomed else { return }
        lastIsZoomed = isZoomed
        let callback = onZoomStateChange
        // Defer past UIScrollView's layout pass before mutating SwiftUI state.
        Task { @MainActor in callback(isZoomed) }
      }

      func updateZoomScaleIfNeeded(in scrollView: UIScrollView) {
        guard let image = imageView?.image else { return }
        let boundsSize = scrollView.bounds.size
        guard boundsSize.width > 0, boundsSize.height > 0, boundsSize != lastBoundsSize else { return }
        // Changing zoomScale mid-pinch desyncs UIScrollView's gesture state.
        if let pinch = scrollView.pinchGestureRecognizer, pinch.state == .began || pinch.state == .changed {
          Task { @MainActor [weak self, weak scrollView] in
            guard let scrollView else { return }
            self?.updateZoomScaleIfNeeded(in: scrollView)
          }
          return
        }

        let previousMinScale = lastMinScale
        let wasZoomed = lastIsZoomed
        lastBoundsSize = boundsSize

        let minScale = min(boundsSize.width / image.size.width, boundsSize.height / image.size.height)
        // zoomScale is relative to raw image pixels; 5x fit-screen is minScale * 5.
        let maxScale = minScale * 5
        lastMinScale = minScale
        scrollView.minimumZoomScale = minScale
        scrollView.maximumZoomScale = maxScale

        // Recompute scales from the new viewport without touching the zoom view's
        // transformed frame; fit-screen follows the new bounds, zoomed keeps its ratio.
        let targetScale: CGFloat
        if wasZoomed, previousMinScale > 0 {
          let relativeZoom = scrollView.zoomScale / previousMinScale
          targetScale = min(max(minScale * relativeZoom, minScale), maxScale)
        } else {
          targetScale = minScale
        }
        scrollView.zoomScale = targetScale
        centerContent(in: scrollView)
      }

      private func centerContent(in scrollView: UIScrollView) {
        let boundsSize = scrollView.bounds.size
        let contentSize = scrollView.contentSize
        let insetX = max((boundsSize.width - contentSize.width) * 0.5, 0)
        let insetY = max((boundsSize.height - contentSize.height) * 0.5, 0)
        let inset = UIEdgeInsets(top: insetY, left: insetX, bottom: insetY, right: insetX)
        if scrollView.contentInset != inset {
          scrollView.contentInset = inset
        }
      }

      func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
        guard gestureRecognizer === pullPanRecognizer, let scrollView = gestureRecognizer.view as? UIScrollView else {
          return true
        }
        guard scrollView.zoomScale <= scrollView.minimumZoomScale + 0.01 else { return false }
        let velocity = pullPanRecognizer?.velocity(in: scrollView) ?? .zero
        return abs(velocity.y) > abs(velocity.x)
      }

      func gestureRecognizer(
        _ gestureRecognizer: UIGestureRecognizer,
        shouldRecognizeSimultaneouslyWith otherGestureRecognizer: UIGestureRecognizer
      ) -> Bool {
        gestureRecognizer === pullPanRecognizer || otherGestureRecognizer === pullPanRecognizer
      }

      @objc func handlePullPan(_ recognizer: UIPanGestureRecognizer) {
        guard let scrollView = recognizer.view as? UIScrollView else { return }
        switch recognizer.state {
        case .changed:
          guard scrollView.zoomScale <= scrollView.minimumZoomScale + 0.01 else { return }
          onPullChanged(recognizer.translation(in: scrollView).y)
        case .ended:
          guard scrollView.zoomScale <= scrollView.minimumZoomScale + 0.01 else {
            onPullEnded(0, 0, scrollView.bounds.height)
            return
          }
          onPullEnded(
            recognizer.translation(in: scrollView).y,
            recognizer.velocity(in: scrollView).y,
            scrollView.bounds.height
          )
        case .cancelled, .failed:
          onPullEnded(0, 0, scrollView.bounds.height)
        default:
          break
        }
      }

      @objc func handleSingleTap(_ recognizer: UITapGestureRecognizer) {
        onSingleTap()
      }

      @objc func handleDoubleTap(_ recognizer: UITapGestureRecognizer) {
        guard let scrollView = recognizer.view as? UIScrollView else { return }
        let minScale = scrollView.minimumZoomScale
        if scrollView.zoomScale > minScale + 0.01 {
          scrollView.setZoomScale(minScale, animated: true)
          return
        }

        let targetScale = min(minScale * 2.5, scrollView.maximumZoomScale)
        let tapPoint = recognizer.location(in: imageView)
        let size = scrollView.bounds.size
        let rect = CGRect(
          x: tapPoint.x - size.width / (2 * targetScale),
          y: tapPoint.y - size.height / (2 * targetScale),
          width: size.width / targetScale,
          height: size.height / targetScale
        )
        scrollView.zoom(to: rect, animated: true)
      }
    }
  }
#endif
