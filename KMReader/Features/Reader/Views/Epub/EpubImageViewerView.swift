#if os(iOS)
  import ImageIO
  import SwiftUI
  import UIKit

  /// Full-screen viewer for a long-pressed EPUB image.
  ///
  /// Paged EPUB has no pinch zoom of its own (the injected viewport pins
  /// `maximum-scale=1`), which is why this viewer carries the zoom, matching the
  /// Android reader: double-tap toggles 1x/2.5x about the tapped point, pinch goes
  /// to 5x, drag pans, and a single tap at 1x closes. The bytes come from the same
  /// resource file the page was painted from, so an offline book works; the top
  /// bar offers only Share (the system sheet saves to Photos or Files, including
  /// vector plates ImageIO cannot decode) and Close.
  struct EpubImageViewerView: View {
    let target: EpubImageTarget
    let onDismiss: () -> Void

    @State private var image: UIImage?
    @State private var loadFailed = false

    /// Bounds the decoded long edge so a very large plate cannot exhaust memory.
    nonisolated private static let maxPixelSize = 4096

    var body: some View {
      ZStack {
        Color.black.ignoresSafeArea()

        if let image {
          ZoomableImageView(image: image, onDismiss: onDismiss)
            .ignoresSafeArea()
        } else if loadFailed {
          Text("Couldn't open this image")
            .foregroundStyle(.white)
            .padding()
        } else {
          ProgressView()
            .tint(.white)
        }

        VStack {
          HStack {
            Button {
              ShareHelper.share(items: [target.fileURL])
            } label: {
              Image(systemName: AppIcon.share)
                .font(.headline)
                .foregroundStyle(.white)
                .padding(12)
                .background(.black.opacity(0.45), in: Circle())
                .contentShape(Rectangle())
            }
            .adaptiveButtonStyle(.plain)
            .accessibilityLabel(Text("Share"))
            .padding()

            Spacer()

            Button(action: onDismiss) {
              Image(systemName: AppIcon.close)
                .font(.headline)
                .foregroundStyle(.white)
                .padding(12)
                .background(.black.opacity(0.45), in: Circle())
                .contentShape(Rectangle())
            }
            .adaptiveButtonStyle(.plain)
            .accessibilityLabel(Text("Close"))
            .padding()
          }
          Spacer()
        }
      }
      .task(id: target.id) {
        await loadImage()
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
    let onDismiss: () -> Void

    func makeCoordinator() -> Coordinator {
      Coordinator(onDismiss: onDismiss)
    }

    func makeUIView(context: Context) -> UIScrollView {
      let scrollView = ZoomScrollView()
      scrollView.delegate = context.coordinator
      scrollView.minimumZoomScale = 1
      scrollView.maximumZoomScale = 5
      scrollView.bouncesZoom = true
      scrollView.showsHorizontalScrollIndicator = false
      scrollView.showsVerticalScrollIndicator = false
      scrollView.contentInsetAdjustmentBehavior = .never
      scrollView.backgroundColor = .black
      scrollView.onLayout = { [weak coordinator = context.coordinator] scrollView in
        coordinator?.layoutImage(in: scrollView)
      }

      let imageView = UIImageView(image: image)
      imageView.contentMode = .scaleAspectFit
      scrollView.addSubview(imageView)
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
      context.coordinator.onDismiss = onDismiss
      guard context.coordinator.imageView?.image !== image else { return }
      context.coordinator.imageView?.image = image
      scrollView.setZoomScale(1, animated: false)
      context.coordinator.layoutImage(in: scrollView)
    }

    final class Coordinator: NSObject, UIScrollViewDelegate {
      var onDismiss: () -> Void
      weak var imageView: UIImageView?
      private var lastViewportSize: CGSize = .zero

      init(onDismiss: @escaping () -> Void) {
        self.onDismiss = onDismiss
      }

      func viewForZooming(in scrollView: UIScrollView) -> UIView? {
        imageView
      }

      func scrollViewDidZoom(_ scrollView: UIScrollView) {
        centerImage(in: scrollView)
      }

      func layoutImage(in scrollView: UIScrollView) {
        guard let imageView else { return }
        let size = scrollView.bounds.size
        guard size.width > 0, size.height > 0 else { return }

        // Resizing while zoomed (rotation, Split View) invalidates the scaled
        // frame; reset to 1x before writing identity-transform geometry.
        if lastViewportSize != .zero, lastViewportSize != size, imageView.transform != .identity {
          scrollView.setZoomScale(1, animated: false)
        }
        lastViewportSize = size

        // Keep the zoom view's frame at the scroll view's bounds with a zero
        // origin: UIScrollView derives contentSize and zoom(to:) offsets from it.
        if imageView.transform == .identity {
          if imageView.frame != CGRect(origin: .zero, size: size) {
            imageView.frame = CGRect(origin: .zero, size: size)
          }
          if scrollView.contentSize != size {
            scrollView.contentSize = size
          }
        }
        centerImage(in: scrollView)
      }

      @objc func handleSingleTap(_ recognizer: UITapGestureRecognizer) {
        guard let scrollView = recognizer.view as? UIScrollView else { return }
        if scrollView.zoomScale > 1.01 {
          scrollView.setZoomScale(1, animated: true)
        } else {
          onDismiss()
        }
      }

      @objc func handleDoubleTap(_ recognizer: UITapGestureRecognizer) {
        guard let scrollView = recognizer.view as? UIScrollView,
          let imageView, let image = imageView.image
        else { return }
        if scrollView.zoomScale > 1.01 {
          scrollView.setZoomScale(1, animated: true)
          return
        }
        let targetScale: CGFloat = 2.5
        // Anchor to the painted image rect, not the letterbox bars, so edge taps
        // clamp against the image rather than the off-image background.
        let imageRect = Self.fittedImageRect(imageSize: image.size, in: imageView.bounds)
        let point = recognizer.location(in: imageView)
        let anchor = CGPoint(
          x: min(max(point.x, imageRect.minX), imageRect.maxX),
          y: min(max(point.y, imageRect.minY), imageRect.maxY)
        )
        let size = imageRect.size
        let rect = CGRect(
          x: anchor.x - size.width / (2 * targetScale),
          y: anchor.y - size.height / (2 * targetScale),
          width: size.width / targetScale,
          height: size.height / targetScale
        )
        scrollView.zoom(to: rect, animated: true)
      }

      private static func fittedImageRect(imageSize: CGSize, in bounds: CGRect) -> CGRect {
        guard imageSize.width > 0, imageSize.height > 0, bounds.width > 0, bounds.height > 0 else {
          return bounds
        }
        let scale = min(bounds.width / imageSize.width, bounds.height / imageSize.height)
        let size = CGSize(width: imageSize.width * scale, height: imageSize.height * scale)
        return CGRect(
          x: bounds.midX - size.width * 0.5,
          y: bounds.midY - size.height * 0.5,
          width: size.width,
          height: size.height
        )
      }

      private func centerImage(in scrollView: UIScrollView) {
        guard let imageView else { return }
        let offsetX = max((scrollView.bounds.width - scrollView.contentSize.width) * 0.5, 0)
        let offsetY = max((scrollView.bounds.height - scrollView.contentSize.height) * 0.5, 0)
        imageView.center = CGPoint(
          x: scrollView.contentSize.width * 0.5 + offsetX,
          y: scrollView.contentSize.height * 0.5 + offsetY
        )
      }
    }
  }
#endif
