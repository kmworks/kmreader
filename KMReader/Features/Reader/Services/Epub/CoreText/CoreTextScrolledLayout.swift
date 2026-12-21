#if os(iOS) || os(macOS)
  import YueduCoreTextTypography
  import YueduCoreText

  /// One scrollable chapter session: horizontal chapters lay out incrementally
  /// per viewport on `BrowserViewportLayoutOwner`; vertical chapters fall back
  /// to a continuous document built off the main thread.
  nonisolated enum CoreTextScrolledLayout {
    /// `pageBackgroundImage` is the resolved `owner.facts.pageBackground` image,
    /// which viewport snapshots leave for the scroll host to paint.
    case viewport(
      owner: BrowserViewportLayoutOwner, snapshot: BrowserViewportSnapshot, pageBackgroundImage: PlatformImage?
    )
    /// Vertical-rl continuous documents extend along x from the right edge.
    case continuous(document: BrowserScrollDocument, writingMode: ReaderWritingMode)
  }
#endif
