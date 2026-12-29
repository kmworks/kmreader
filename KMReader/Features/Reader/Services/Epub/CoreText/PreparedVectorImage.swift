#if os(iOS) || os(macOS)
  /// One SVG image file referenced by a chapter, identified by content, fragment, and
  /// whether it takes dark-mode line-art adaptation (CSS backgrounds never do). The
  /// encoded file bytes live once per digest in `PreparedExternalEmbeds.vectorImagePayloads`.
  nonisolated struct PreparedVectorImage: Hashable, Sendable {
    let digest: String
    let fragment: String?
    let adaptsToDarkMode: Bool

    var sourceKey: String {
      let prefix = adaptsToDarkMode ? "svg-file:" : "svg-file-raw:"
      return prefix + digest + (fragment.map { "#\($0)" } ?? "")
    }
  }
#endif
