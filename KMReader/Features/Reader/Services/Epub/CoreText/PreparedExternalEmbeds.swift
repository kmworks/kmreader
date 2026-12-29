#if os(iOS) || os(macOS)
  import CoreGraphics
  import YueduCoreText

  /// Sendable embed work handed from background evaluation to the main-actor renderer.
  nonisolated struct PreparedExternalEmbeds: Sendable {
    let requests: [BrowserExternalRenderRequest]
    /// Every SVG image source in the chapter, including ones dropped by the per-chapter
    /// budget, so none of them falls back to native decoding.
    let vectorImagesBySource: [String: PreparedVectorImage]
    /// Distinct vector images admitted within the per-chapter budget.
    let renderableVectorImages: [PreparedVectorImage]
    /// Base64-encoded SVG files keyed by content digest.
    let vectorImagePayloads: [String: String]
    /// The line width (excluding reader margins) the cascade laid the chapter out in.
    let renderWidth: CGFloat
  }
#endif
