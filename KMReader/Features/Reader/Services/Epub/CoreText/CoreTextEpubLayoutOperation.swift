#if os(iOS) || os(macOS)
  import Foundation
  import YueduCoreText
  import YueduCoreTextTypography

  #if os(iOS)
    import UIKit
  #elseif os(macOS)
    import AppKit
  #endif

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
      let (evaluation, baseImageLoader, spreadBuilder, writingMode, preparedEmbeds) = try await Self.prepareEvaluation(
        input: input)
      let imageLoader = try await resolveImageLoader(
        base: baseImageLoader,
        preparedEmbeds: preparedEmbeds
      )
      guard !isCancelled, !Task.isCancelled else {
        throw HTMLLayoutError.cancelled
      }
      let owner = try BrowserPageLayoutOwner(
        evaluation: evaluation,
        imageLoader: imageLoader,
        generation: input.generation
      )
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
      let (evaluation, baseImageLoader, _, writingMode, preparedEmbeds) = try await Self.prepareEvaluation(input: input)
      let imageLoader = try await resolveImageLoader(
        base: baseImageLoader,
        preparedEmbeds: preparedEmbeds
      )
      guard !isCancelled, !Task.isCancelled else {
        throw HTMLLayoutError.cancelled
      }
      if writingMode == .horizontal {
        return try await Self.makeViewportLayout(evaluation: evaluation, imageLoader: imageLoader)
      }
      return try await Self.makeContinuousLayout(
        evaluation: evaluation, imageLoader: imageLoader, writingMode: writingMode)
    }

    func cancel() {
      isCancelled = true
      pageOwner?.cancel()
      pageOwner = nil
    }

    /// Draws MathML and vector SVG elements requested by the evaluation on the
    /// main actor, then serves them ahead of chapter resources. If any embed
    /// cannot be drawn, the chapter surfaces the unsupported error (with the
    /// explicit WebView opt-in) instead of silently showing blanks. An SVG image
    /// file that cannot be drawn is left out like any other broken image.
    private func resolveImageLoader(
      base: @escaping @Sendable (String) -> PlatformImage?,
      preparedEmbeds: PreparedExternalEmbeds
    ) async throws -> @Sendable (String) -> PlatformImage? {
      // Mandatory embeds run first so an unsupported formula fails fast instead of
      // waiting behind optional SVG image files.
      let result = try await render(preparedEmbeds.requests, width: preparedEmbeds.renderWidth)
      guard result.failedKinds.isEmpty else {
        let features = result.failedKinds.map { kind -> UnsupportedFeature in
          switch kind {
          case .mathML: return .mathML
          case .vectorSVG: return .unsupportedSVG
          }
        }
        throw HTMLLayoutError.unsupported(features)
      }
      let vectorImagesBySource = preparedEmbeds.vectorImagesBySource
      var vectorImages: [String: CoreTextRenderedEmbedImage] = [:]
      if !preparedEmbeds.renderableVectorImages.isEmpty {
        let renderedVectors = await CoreTextExternalEmbedRenderer.shared.renderVectorImages(
          preparedEmbeds.renderableVectorImages,
          payloads: preparedEmbeds.vectorImagePayloads,
          chapterURL: input.chapterURL,
          rootURL: input.rootURL,
          theme: input.theme,
          renderWidth: preparedEmbeds.renderWidth
        )
        if isCancelled || Task.isCancelled { throw HTMLLayoutError.cancelled }
        vectorImages = vectorImagesBySource.compactMapValues { renderedVectors.images[$0.sourceKey] }
      }
      let rendered = result.images.merging(vectorImages) { embed, _ in embed }
      guard !rendered.isEmpty || !vectorImagesBySource.isEmpty else { return base }
      return { source in
        if let image = rendered[source]?.makeImage() {
          return image
        }
        // An SVG file that failed to render or exceeded the budget is left out rather
        // than handed back to native decoding (`NSImage` would accept it on macOS).
        if vectorImagesBySource[source] != nil {
          return nil
        }
        return base(source)
      }
    }

    private func render(
      _ requests: [BrowserExternalRenderRequest], width: CGFloat
    ) async throws -> CoreTextExternalEmbedRenderer.RenderResult {
      let result = await CoreTextExternalEmbedRenderer.shared.render(
        requests: requests,
        chapterURL: input.chapterURL,
        rootURL: input.rootURL,
        theme: input.theme,
        renderWidth: width
      )
      if isCancelled || Task.isCancelled { throw HTMLLayoutError.cancelled }
      return result
    }

    // MARK: - Background pipeline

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
    nonisolated private static func makeViewportLayout(
      evaluation: sending BrowserChapterEvaluation,
      imageLoader: @escaping @Sendable (String) -> PlatformImage?
    ) async throws -> CoreTextScrolledLayout {
      let document = try HTMLLayoutDocument(evaluation: evaluation, imageLoader: imageLoader)
      let owner = try BrowserViewportLayoutOwner(document: document, validateCapabilities: false)
      let backgroundImage = owner.facts.pageBackground?.imageSource.flatMap { imageLoader($0) }
      return .viewport(owner: owner, snapshot: owner.initialSnapshot, pageBackgroundImage: backgroundImage)
    }

    /// BrowserViewportSession is horizontal-only; vertical chapters still lay
    /// out as one continuous document, off the main thread.
    @concurrent
    nonisolated private static func makeContinuousLayout(
      evaluation: sending BrowserChapterEvaluation,
      imageLoader: @escaping @Sendable (String) -> PlatformImage?,
      writingMode: ReaderWritingMode
    ) async throws -> CoreTextScrolledLayout {
      let document = try HTMLLayoutDocument(evaluation: evaluation, imageLoader: imageLoader)
      let scrollDocument = try document.prepareContinuous(validateCapabilities: false).makeDocument()
      return .continuous(document: scrollDocument, writingMode: writingMode)
    }

    /// Mirrors `HTMLLayoutDocument`'s admission while keeping the parsed style tree for
    /// the layout that follows. Unlike it, a missing image never fails the chapter.
    @concurrent
    nonisolated private static func prepareEvaluation(
      input: CoreTextChapterLayoutInput
    ) async throws
      -> sending (
        evaluation: BrowserChapterEvaluation,
        imageLoader: @Sendable (String) -> PlatformImage?,
        spreadBuilder: CoreTextEpubSpreadBuilder,
        writingMode: ReaderWritingMode,
        preparedEmbeds: PreparedExternalEmbeds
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
      // Include `<object>` pictures: a missing one no longer fails the chapter, and an
      // SVG one must reach the renderer rather than native decoding.
      let imageSources = try HTMLResourceReferences.imageSources(
        in: frontendInput.html, includingFallbackPictures: true)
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
      configuration.supportedExternalEmbeds = [.mathML, .vectorSVG]
      let configurationRenderWidth = configuration.renderWidth
      let evaluation = await BrowserChapterDocument.evaluate(
        parsed,
        configuration: configuration,
        writingMode: writingMode
      )
      guard evaluation.capabilities.supported else {
        throw HTMLLayoutError.unsupported(evaluation.capabilities.unsupportedFeatures)
      }
      let backgroundSources = Set(evaluation.backgroundImageSources)
      let vectorImages = try CoreTextEpubResourceLoader.vectorImages(
        among: imageSources.union(backgroundSources),
        backgrounds: backgroundSources,
        rootURL: resourceRootURL,
        chapterURL: resourceChapterURL
      )
      let adaptedImages = CoreTextEpubResourceLoader.prepareDarkLineArt(
        sources: imageSources.subtracting(vectorImages.bySource.keys),
        excluding: backgroundSources,
        palette: darkPalette,
        rootURL: resourceRootURL,
        chapterURL: resourceChapterURL
      )
      let imageLoader = CoreTextEpubResourceLoader.makeImageLoader(
        adaptedImages: adaptedImages,
        rootURL: resourceRootURL,
        chapterURL: resourceChapterURL
      )
      return (
        evaluation, imageLoader, spreadBuilder, writingMode,
        PreparedExternalEmbeds(
          requests: evaluation.externalRenderRequests,
          vectorImagesBySource: vectorImages.bySource,
          renderableVectorImages: vectorImages.renderable,
          vectorImagePayloads: vectorImages.payloads,
          renderWidth: configurationRenderWidth
        )
      )
    }
  }
#endif
