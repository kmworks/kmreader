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
  /// resource file the page was painted from, so an offline book works.
  struct EpubImageViewerView: View {
    let target: EpubImageTarget
    let onDismiss: () -> Void

    @State private var image: UIImage?
    @State private var loadFailed = false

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
            Spacer()
            Button(action: onDismiss) {
              Image(systemName: "xmark")
                .font(.headline)
                .foregroundStyle(.white)
                .padding(12)
                .background(.black.opacity(0.45), in: Circle())
            }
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
      let fileURL = target.fileURL
      do {
        let data = try await Task.detached(priority: .userInitiated) {
          try Data(contentsOf: fileURL)
        }.value
        let decoded = Self.decode(data: data)
        if let decoded {
          image = decoded
        } else {
          loadFailed = true
        }
      } catch {
        loadFailed = true
      }
    }

    /// Decodes at a bounded size so a very large plate cannot exhaust memory.
    /// ImageIO has no vector decoder, so an SVG fails here and the viewer says so;
    /// saving it can still work because that path copies the bytes untouched.
    private static func decode(data: Data) -> UIImage? {
      let options: [CFString: Any] = [kCGImageSourceShouldCache: false]
      guard let source = CGImageSourceCreateWithData(data as CFData, options as CFDictionary) else { return nil }
      let thumbnailOptions: [CFString: Any] = [
        kCGImageSourceCreateThumbnailFromImageAlways: true,
        kCGImageSourceCreateThumbnailWithTransform: true,
        kCGImageSourceThumbnailMaxPixelSize: 4096,
        kCGImageSourceShouldCacheImmediately: true,
      ]
      guard let cgImage = CGImageSourceCreateThumbnailAtIndex(source, 0, thumbnailOptions as CFDictionary) else {
        return nil
      }
      return UIImage(cgImage: cgImage)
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
      imageView.isUserInteractionEnabled = true
      scrollView.addSubview(imageView)
      context.coordinator.imageView = imageView

      let doubleTap = UITapGestureRecognizer(target: context.coordinator, action: #selector(Coordinator.handleDoubleTap(_:)))
      doubleTap.numberOfTapsRequired = 2
      scrollView.addGestureRecognizer(doubleTap)

      let singleTap = UITapGestureRecognizer(target: context.coordinator, action: #selector(Coordinator.handleSingleTap(_:)))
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
        if imageView.bounds.size != size {
          imageView.frame = CGRect(origin: .zero, size: size)
        }
        if scrollView.zoomScale <= 1.01, scrollView.contentSize != size {
          scrollView.contentSize = size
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
        guard let scrollView = recognizer.view as? UIScrollView, let imageView else { return }
        if scrollView.zoomScale > 1.01 {
          scrollView.setZoomScale(1, animated: true)
          return
        }
        let targetScale: CGFloat = 2.5
        let point = recognizer.location(in: imageView)
        let size = imageView.bounds.size
        let rect = CGRect(
          x: point.x - size.width / (2 * targetScale),
          y: point.y - size.height / (2 * targetScale),
          width: size.width / targetScale,
          height: size.height / targetScale
        )
        scrollView.zoom(to: rect, animated: true)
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
