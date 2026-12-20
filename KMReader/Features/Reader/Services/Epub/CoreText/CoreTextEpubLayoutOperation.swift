#if os(iOS)
  import UIKit
  import YueduCoreText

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
      let (owner, spreadBuilder, writingMode) = try await Self.makePageOwner(input: input)
      guard !isCancelled, !Task.isCancelled else {
        owner.cancel()
        throw HTMLLayoutError.cancelled
      }
      pageOwner = owner
      defer { pageOwner = nil }
      return try await Self.finishPagedChapter(
        owner: owner,
        spreadBuilder: spreadBuilder,
        writingMode: writingMode,
        spineIndex: spineIndex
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
    ) async throws -> (BrowserPageLayoutOwner, CoreTextEpubSpreadBuilder, ReaderWritingMode) {
      let (evaluation, imageLoader, spreadBuilder, writingMode) = try await prepareEvaluation(input: input)
      let owner = try BrowserPageLayoutOwner(
        evaluation: evaluation,
        imageLoader: imageLoader,
        generation: input.generation
      )
      return (owner, spreadBuilder, writingMode)
    }

    @concurrent
    nonisolated private static func finishPagedChapter(
      owner: BrowserPageLayoutOwner,
      spreadBuilder: CoreTextEpubSpreadBuilder,
      writingMode: ReaderWritingMode,
      spineIndex: Int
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
        sourceText: facts.sourceText,
        anchorOffsets: facts.anchorOffsets,
        writingMode: writingMode,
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
      return try makeContinuousLayout(evaluation: evaluation, imageLoader: imageLoader, writingMode: writingMode)
    }

    nonisolated private static func makeViewportLayout(
      evaluation: sending BrowserChapterEvaluation,
      imageLoader: @escaping @Sendable (String) -> UIImage?
    ) throws -> CoreTextScrolledLayout {
      let document = try HTMLLayoutDocument(evaluation: evaluation, imageLoader: imageLoader)
      let owner = try BrowserViewportLayoutOwner(document: document, validateCapabilities: false)
      let backgroundImage = owner.facts.pageBackground?.imageSource.flatMap { imageLoader($0) }
      return .viewport(owner: owner, snapshot: owner.initialSnapshot, pageBackgroundImage: backgroundImage)
    }

    /// BrowserViewportSession is horizontal-only; vertical chapters still lay
    /// out as one continuous document, off the main thread.
    nonisolated private static func makeContinuousLayout(
      evaluation: sending BrowserChapterEvaluation,
      imageLoader: @escaping @Sendable (String) -> UIImage?,
      writingMode: ReaderWritingMode
    ) throws -> CoreTextScrolledLayout {
      let document = try HTMLLayoutDocument(evaluation: evaluation, imageLoader: imageLoader)
      let scrollDocument = try document.prepareContinuous(validateCapabilities: false).makeDocument()
      return .continuous(document: scrollDocument, writingMode: writingMode)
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
        customFontPath: input.customFontPath,
        darkPalette: CoreTextDarkModeAdapter.Palette(theme: input.theme)
      )
      let frontendInput = try resourceLoader.makeInput(
        userStylesheet: CoreTextEpubLayoutConfiguration.makeUserStylesheet(
          preferences: input.preferences,
          theme: input.theme
        ),
        baseStylesheet: CoreTextEpubLayoutConfiguration.baseStylesheet(preferences: input.preferences)
      )
      let imageSources = try HTMLResourceReferences.imageSources(
        in: frontendInput.html, includingFallbackPictures: false)
      let rawImageLoader = resourceLoader.rawImageLoader
      for source in imageSources {
        try Task.checkCancellation()
        guard rawImageLoader(source) != nil else {
          throw HTMLLayoutError.resourceFailure(source)
        }
      }
      let parsed = try await BrowserChapterDocument.parse(input: frontendInput)
      try Task.checkCancellation()
      // The chapter's own principal writing mode (`<html>`/`<body>` cascade)
      // decides first, so CSS-vertical books without RTL/vertical metadata and
      // horizontal colophons in vertical books both lay out as authored.
      let writingMode =
        parsed.principalWritingMode
        ?? CoreTextEpubLayoutConfiguration.metadataWritingMode(
          language: input.publicationLanguage,
          readingProgression: input.publicationReadingProgression
        )
      let layout = CoreTextEpubLayoutConfiguration(
        preferences: input.preferences,
        theme: input.theme,
        flowStyle: input.flowStyle,
        viewportSize: input.viewportSize,
        publicationLanguage: input.publicationLanguage,
        publicationReadingProgression: input.publicationReadingProgression,
        writingMode: writingMode
      )
      let resourceRootURL = resourceLoader.rootURL
      let resourceChapterURL = resourceLoader.chapterURL
      let darkPalette = resourceLoader.darkPalette
      let spreadBuilder = layout.spreadBuilder
      var configuration = layout.configuration
      configuration.fontResolver = resourceLoader.fontResolver
      let evaluation = await BrowserChapterDocument.evaluate(
        parsed,
        configuration: configuration,
        writingMode: writingMode
      )
      guard evaluation.capabilities.supported else {
        throw HTMLLayoutError.unsupported(evaluation.capabilities.unsupportedFeatures)
      }
      let adaptedImages = CoreTextEpubResourceLoader.prepareDarkLineArt(
        sources: imageSources,
        excluding: Set(evaluation.backgroundImageSources),
        palette: darkPalette,
        rootURL: resourceRootURL,
        chapterURL: resourceChapterURL
      )
      let imageLoader = CoreTextEpubResourceLoader.makeImageLoader(
        adaptedImages: adaptedImages,
        rootURL: resourceRootURL,
        chapterURL: resourceChapterURL
      )
      return (evaluation, imageLoader, spreadBuilder, writingMode)
    }
  }
#endif
