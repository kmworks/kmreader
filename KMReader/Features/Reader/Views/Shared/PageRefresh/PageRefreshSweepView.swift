#if os(iOS) || os(tvOS)
  import UIKit

  /// Mask for a Kindle-style sweeping page refresh: a straight, soft-edged band travels from
  /// one edge, either revealing the incoming page (masking it) or concealing the outgoing one
  /// (masking a snapshot that sits above the already-turned live page).
  ///
  /// The band and ghost are one-dimensional ramps generated once per edge/polarity and
  /// stretched; progress only moves frames, so the sweep is animatable through
  /// `UIView.animate` and costs nothing per frame. `ghostView` is a companion overlay the host
  /// places above both pages; it tracks the band and tints the mid-transition region gray.
  @MainActor
  final class PageRefreshSweepView: UIView {
    enum Edge: Equatable {
      case left
      case right
      case top
      case bottom

      var isVertical: Bool {
        self == .top || self == .bottom
      }
    }

    enum Polarity: Equatable {
      /// Masks the incoming page: visible where the sweep has passed.
      case revealIncoming
      /// Masks the outgoing page: visible where the sweep has not reached yet.
      case concealOutgoing
    }

    private struct TextureKey: Equatable {
      let edge: Edge
      let polarity: Polarity
    }

    private enum Metrics {
      /// Band length as a fraction of the sweep extent.
      static let bandRatio: CGFloat = 0.16
      static let minimumBandLength: CGFloat = 48
      /// Ramp samples along the band; linear filtering smooths between them.
      static let rampSamples = 64
      static let ghostPeakAlpha: Float = 0.1
      static let ghostWhite: Float = 0.45
    }

    let ghostView = UIImageView()
    private let solidView = UIView()
    private let bandView = UIImageView()
    private var textureKey: TextureKey?
    private var edge: Edge = .right
    private var polarity: Polarity = .revealIncoming
    private var progress: CGFloat = 0

    override init(frame: CGRect) {
      super.init(frame: frame)
      isUserInteractionEnabled = false
      solidView.backgroundColor = .black
      bandView.contentMode = .scaleToFill
      ghostView.contentMode = .scaleToFill
      ghostView.isUserInteractionEnabled = false
      addSubview(solidView)
      addSubview(bandView)
    }

    required init?(coder: NSCoder) {
      fatalError("init(coder:) has not been implemented")
    }

    func update(size: CGSize, edge: Edge, polarity: Polarity = .revealIncoming, progress: CGFloat) {
      self.edge = edge
      self.polarity = polarity
      self.progress = min(max(progress, 0), 1)
      bounds = CGRect(origin: .zero, size: size)
      center = CGPoint(x: size.width / 2, y: size.height / 2)
      let key = TextureKey(edge: edge, polarity: polarity)
      if key != textureKey {
        textureKey = key
        let textures = Self.makeTextures(edge: edge, polarity: polarity)
        UIView.performWithoutAnimation {
          bandView.image = textures.band
          ghostView.image = textures.ghost
        }
      }
      layoutSweep()
    }

    private func layoutSweep() {
      let size = bounds.size
      let extent = edge.isVertical ? size.height : size.width
      let band = Self.bandLength(for: extent)
      // `front` is the tip of the band, measured from the reveal edge along the sweep.
      let front = progress * (extent + band)
      switch polarity {
      case .revealIncoming:
        solidView.frame = sweepRect(start: 0, length: max(front - band, 0), extent: extent, in: size)
      case .concealOutgoing:
        let start = max(front, 0)
        solidView.frame = sweepRect(start: start, length: max(extent - start, 0), extent: extent, in: size)
      }
      bandView.frame = sweepRect(start: front - band, length: band, extent: extent, in: size)
      ghostView.frame = bandView.frame
    }

    private func sweepRect(start: CGFloat, length: CGFloat, extent: CGFloat, in size: CGSize) -> CGRect {
      switch edge {
      case .left:
        return CGRect(x: start, y: 0, width: length, height: size.height)
      case .right:
        return CGRect(x: extent - start - length, y: 0, width: length, height: size.height)
      case .top:
        return CGRect(x: 0, y: start, width: size.width, height: length)
      case .bottom:
        return CGRect(x: 0, y: extent - start - length, width: size.width, height: length)
      }
    }

    private static func bandLength(for extent: CGFloat) -> CGFloat {
      max(extent * Metrics.bandRatio, Metrics.minimumBandLength)
    }

    /// Builds the band mask ramp and the matching ghost tint, which peaks where the mask is
    /// half-way. Revealing ramps are opaque toward the reveal edge; concealing ramps invert.
    private static func makeTextures(edge: Edge, polarity: Polarity) -> (band: UIImage?, ghost: UIImage?) {
      let count = Metrics.rampSamples
      let width = edge.isVertical ? 1 : count
      let height = edge.isVertical ? count : 1
      var bandPixels = [UInt8](repeating: 0, count: count * 4)
      var ghostPixels = [UInt8](repeating: 0, count: count * 4)

      for index in 0..<count {
        // 0 at the revealed side of the band, 1 at the unrevealed side.
        let t = Float(index) / Float(count - 1)
        let revealAlpha = 1 - smoothstep(t)
        let alpha = polarity == .revealIncoming ? revealAlpha : 1 - revealAlpha
        let ghostAlpha = Metrics.ghostPeakAlpha * 4 * alpha * (1 - alpha)
        let pixel = (edge == .right || edge == .bottom) ? count - 1 - index : index
        let offset = pixel * 4
        // Premultiplied black: only alpha matters for masking.
        bandPixels[offset + 3] = byte(alpha)
        let premultipliedGray = byte(Metrics.ghostWhite * ghostAlpha)
        ghostPixels[offset] = premultipliedGray
        ghostPixels[offset + 1] = premultipliedGray
        ghostPixels[offset + 2] = premultipliedGray
        ghostPixels[offset + 3] = byte(ghostAlpha)
      }

      return (
        image(from: bandPixels, width: width, height: height),
        image(from: ghostPixels, width: width, height: height)
      )
    }

    private static func image(from pixels: [UInt8], width: Int, height: Int) -> UIImage? {
      guard let provider = CGDataProvider(data: Data(pixels) as CFData),
        let image = CGImage(
          width: width,
          height: height,
          bitsPerComponent: 8,
          bitsPerPixel: 32,
          bytesPerRow: width * 4,
          space: CGColorSpaceCreateDeviceRGB(),
          bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
          provider: provider,
          decode: nil,
          shouldInterpolate: true,
          intent: .defaultIntent
        )
      else { return nil }
      return UIImage(cgImage: image)
    }

    private static func byte(_ value: Float) -> UInt8 {
      UInt8((min(max(value, 0), 1) * 255).rounded())
    }

    private static func smoothstep(_ x: Float) -> Float {
      let clamped = min(max(x, 0), 1)
      return clamped * clamped * (3 - 2 * clamped)
    }
  }
#endif
