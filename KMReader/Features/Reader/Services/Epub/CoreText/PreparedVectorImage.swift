#if os(iOS) || os(macOS)
  /// One SVG image file referenced by a chapter, identified by content and fragment.
  /// The encoded file bytes live once per digest in `PreparedExternalEmbeds.vectorImagePayloads`.
  nonisolated struct PreparedVectorImage: Hashable, Sendable {
    let digest: String
    let fragment: String?

    var sourceKey: String {
      "svg-file:\(digest)" + (fragment.map { "#\($0)" } ?? "")
    }
  }
#endif
