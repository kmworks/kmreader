#if os(iOS)
  import UIKit
  import YueduCoreText

  /// Fully measured pages of one chapter, built off the main thread.
  nonisolated struct CoreTextPagedChapter {
    let generation: Int
    let sourceText: String
    let anchorOffsets: [String: Int]
    let pages: [DisplayList]
    let linkRegions: [LinkInteractionRegionSet]
  }

  /// One scrollable chapter session: horizontal chapters lay out incrementally
  /// per viewport on `BrowserViewportLayoutOwner`; vertical chapters fall back
  /// to a continuous document built off the main thread.
  nonisolated enum CoreTextScrolledLayout {
    case viewport(owner: BrowserViewportLayoutOwner, snapshot: BrowserViewportSnapshot)
    case continuous(BrowserScrollDocument)
  }

  /// Value inputs for one reload's CoreText layout pipeline.
  nonisolated struct CoreTextChapterLayoutInput: Sendable {
    let rootURL: URL
    let chapterURL: URL
    let customFontPath: String?
    let preferences: EpubThemePreferences
    let theme: ReaderTheme
    let flowStyle: EpubFlowStyle
    let viewportSize: CGSize
    let publicationLanguage: String?
    let publicationReadingProgression: WebPubReadingProgression?
    let generation: Int
  }

  /// Owns one reload's CoreText layout. Resource I/O, parsing, cascade, and
  /// pagination run on the concurrent executor and YueduCoreText's layout
  /// actors; only the measured result returns to the main actor.
  @MainActor
  final class CoreTextEpubLayoutOperation {
    private let input: CoreTextChapterLayoutInput
    private var pageOwner: BrowserPageLayoutOwner?
    private var isCancelled = false

    init(
      rootURL: URL,
      chapterURL: URL,
      preferences: EpubThemePreferences,
      theme: ReaderTheme,
      flowStyle: EpubFlowStyle,
      viewportSize: CGSize,
      publicationLanguage: String?,
      publicationReadingProgression: WebPubReadingProgression?,
      generation: Int
    ) {
      let fontPath = preferences.fontFamily.fontName.flatMap { CustomFontStore.shared.getFontPath(for: $0) }
      input = CoreTextChapterLayoutInput(
        rootURL: rootURL,
        chapterURL: chapterURL,
        customFontPath: fontPath,
        preferences: preferences,
        theme: theme,
        flowStyle: flowStyle,
        viewportSize: viewportSize,
        publicationLanguage: publicationLanguage,
        publicationReadingProgression: publicationReadingProgression,
        generation: generation
      )
    }

    func makePagedChapter(spineIndex: Int) async throws -> sending CoreTextPagedChapter {
      let (owner, spreadBuilder) = try await Self.makePageOwner(input: input)
      guard !isCancelled, !Task.isCancelled else {
        owner.cancel()
        throw HTMLLayoutError.cancelled
      }
      pageOwner = owner
      defer { pageOwner = nil }
      return try await Self.finishPagedChapter(
        owner: owner,
        spreadBuilder: spreadBuilder,
        spineIndex: spineIndex,
        generation: input.generation
      )
    }

    func makeScrolledLayout() async throws -> sending CoreTextScrolledLayout {
      let layout = try await Self.loadScrolledLayout(input: input)
      guard !isCancelled, !Task.isCancelled else {
        throw HTMLLayoutError.cancelled
      }
      return layout
    }

    func cancel() {
      isCancelled = true
      pageOwner?.cancel()
      pageOwner = nil
    }

    // MARK: - Background pipeline

    @concurrent
    nonisolated private static func makePageOwner(
      input: CoreTextChapterLayoutInput
    ) async throws -> (BrowserPageLayoutOwner, CoreTextEpubSpreadBuilder) {
      let (evaluation, imageLoader, spreadBuilder, _) = try await prepareEvaluation(input: input)
      let owner = try BrowserPageLayoutOwner(
        evaluation: evaluation,
        imageLoader: imageLoader,
        generation: input.generation
      )
      return (owner, spreadBuilder)
    }

    @concurrent
    nonisolated private static func finishPagedChapter(
      owner: BrowserPageLayoutOwner,
      spreadBuilder: CoreTextEpubSpreadBuilder,
      spineIndex: Int,
      generation: Int
    ) async throws -> sending CoreTextPagedChapter {
      let facts = try await owner.prepare()
      let fragments = try await owner.finish()
      try Task.checkCancellation()
      let columns = fragments.map {
        DisplayListBuilder.build(for: $0, sourceText: facts.sourceText)
      }
      let pages = spreadBuilder.makeSpreads(from: columns)
      let regions = pages.map {
        LinkInteractionRegionSet.build(from: $0, spineIndex: spineIndex, anchors: facts.linkAnchors)
      }
      return CoreTextPagedChapter(
        generation: generation,
        sourceText: facts.sourceText,
        anchorOffsets: facts.anchorOffsets,
        pages: pages,
        linkRegions: regions
      )
    }

    @concurrent
    nonisolated private static func loadScrolledLayout(
      input: CoreTextChapterLayoutInput
    ) async throws -> sending CoreTextScrolledLayout {
      let (evaluation, imageLoader, _, writingMode) = try await prepareEvaluation(input: input)
      if writingMode == .horizontal {
        return try makeViewportLayout(evaluation: evaluation, imageLoader: imageLoader)
      }
      return try makeContinuousLayout(evaluation: evaluation, imageLoader: imageLoader)
    }

    nonisolated private static func makeViewportLayout(
      evaluation: sending BrowserChapterEvaluation,
      imageLoader: @escaping @Sendable (String) -> UIImage?
    ) throws -> CoreTextScrolledLayout {
      let document = try HTMLLayoutDocument(evaluation: evaluation, imageLoader: imageLoader)
      let owner = try BrowserViewportLayoutOwner(document: document, validateCapabilities: false)
      return .viewport(owner: owner, snapshot: owner.initialSnapshot)
    }

    /// BrowserViewportSession is horizontal-only; vertical chapters still lay
    /// out as one continuous document, off the main thread.
    nonisolated private static func makeContinuousLayout(
      evaluation: sending BrowserChapterEvaluation,
      imageLoader: @escaping @Sendable (String) -> UIImage?
    ) throws -> CoreTextScrolledLayout {
      let document = try HTMLLayoutDocument(evaluation: evaluation, imageLoader: imageLoader)
      let scrollDocument = try document.prepareContinuous(validateCapabilities: false).makeDocument()
      return .continuous(scrollDocument)
    }

    /// Mirrors `HTMLLayoutDocument`'s validation (image resources + admission)
    /// while keeping the parsed style tree for the layout that follows.
    @concurrent
    nonisolated private static func prepareEvaluation(
      input: CoreTextChapterLayoutInput
    ) async throws
      -> sending (
        evaluation: BrowserChapterEvaluation,
        imageLoader: @Sendable (String) -> UIImage?,
        spreadBuilder: CoreTextEpubSpreadBuilder,
        writingMode: ReaderWritingMode
      )
    {
      let resourceLoader = CoreTextEpubResourceLoader(
        rootURL: input.rootURL,
        chapterURL: input.chapterURL,
        customFontPath: input.customFontPath
      )
      let layout = CoreTextEpubLayoutConfiguration(
        preferences: input.preferences,
        theme: input.theme,
        flowStyle: input.flowStyle,
        viewportSize: input.viewportSize,
        publicationLanguage: input.publicationLanguage,
        publicationReadingProgression: input.publicationReadingProgression
      )
      let frontendInput = try resourceLoader.makeInput(
        userStylesheet: layout.userStylesheet,
        baseStylesheet: layout.baseStylesheet
      )
      let imageLoader = resourceLoader.imageLoader
      for source in try HTMLResourceReferences.imageSources(in: frontendInput.html, includingFallbackPictures: false) {
        try Task.checkCancellation()
        guard imageLoader(source) != nil else {
          throw HTMLLayoutError.resourceFailure(source)
        }
      }
      let spreadBuilder = layout.spreadBuilder
      var configuration = layout.configuration
      configuration.fontResolver = resourceLoader.fontResolver
      let writingMode = configuration.writingMode
      let parsed = try await BrowserChapterDocument.parse(input: frontendInput)
      try Task.checkCancellation()
      let evaluation = await BrowserChapterDocument.evaluate(
        parsed,
        configuration: configuration,
        writingMode: writingMode
      )
      guard evaluation.capabilities.supported else {
        throw HTMLLayoutError.unsupported(evaluation.capabilities.unsupportedFeatures)
      }
      return (evaluation, imageLoader, spreadBuilder, writingMode)
    }
  }
#endif
