#if os(iOS) || os(macOS)
  import CoreGraphics
  import YueduCoreText

  /// Sendable embed work handed from background evaluation to the main-actor renderer.
  nonisolated struct PreparedExternalEmbeds: Sendable {
    let requests: [BrowserExternalRenderRequest]
    /// Image files the platform cannot decode but WebKit can draw, by image source.
    let vectorImages: [String: BrowserExternalRenderRequest]
    /// The line width (excluding reader margins) the cascade laid the chapter out in.
    let renderWidth: CGFloat
  }
#endif
