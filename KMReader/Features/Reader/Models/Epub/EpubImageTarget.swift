#if os(iOS)
  import Foundation

  /// An in-archive image the reader long-pressed.
  ///
  /// `fileURL` is the resolved on-disk resource the page was painted from, so viewing,
  /// saving, and sharing work offline. `href` is the archive-relative path of that
  /// same file, used for identity and diagnostics.
  struct EpubImageTarget: Equatable, Identifiable, Sendable {
    var id: String { "\(chapterIndex):\(href)" }

    let fileURL: URL
    let href: String
    let alt: String
    let chapterIndex: Int
  }

  /// A resolved image plus its bounds in the hit-tested view's coordinate space,
  /// used to lift just the image in the context-menu preview.
  struct EpubImageHit: Sendable {
    let target: EpubImageTarget
    let rect: CGRect
  }

  /// Turns a raw image reference (DOM `currentSrc` or a CoreText display item's
  /// `source`) into a target the reader can actually open.
  ///
  /// Only in-archive resources are accepted: a `data:`/`blob:`/remote image has no
  /// file this reader could re-fetch, so offering view/save for it would produce
  /// actions that fail. This mirrors the Android reader's `EpubImagePress`.
  enum EpubImageTargetResolver {
    /// Matches the Android reader's cap: alt text is only a menu label, and a hostile
    /// document could otherwise send megabytes of it.
    static let maxAltChars = 160

    static func target(
      forSource source: String,
      alt: String?,
      chapterIndex: Int,
      chapterURL: URL,
      rootURL: URL
    ) -> EpubImageTarget? {
      guard isFetchableSource(source) else { return nil }
      guard
        let fileURL = EpubResourceFileLocator.fileURL(
          forSource: source, chapterURL: chapterURL, rootURL: rootURL
        )
      else { return nil }
      guard let href = EpubResourceFileLocator.relativePath(for: fileURL, rootURL: rootURL) else {
        return nil
      }

      let trimmedAlt = (alt ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
      return EpubImageTarget(
        fileURL: fileURL,
        href: href,
        alt: String(trimmedAlt.prefix(maxAltChars)),
        chapterIndex: chapterIndex
      )
    }

    static func isFetchableSource(_ source: String) -> Bool {
      let trimmed = source.trimmingCharacters(in: .whitespacesAndNewlines)
      guard !trimmed.isEmpty else { return false }
      let lowercased = trimmed.lowercased()
      if lowercased.hasPrefix("data:") || lowercased.hasPrefix("blob:") { return false }
      if lowercased.hasPrefix("http://") || lowercased.hasPrefix("https://") { return false }
      if lowercased.hasPrefix("//") { return false }
      return true
    }
  }
#endif
