//
// EpubReaderView.swift
//
//

#if os(iOS) || os(macOS)
  import SwiftUI

  struct EpubReaderView: View {
    private let sessionID: UUID
    private let book: Book
    private let incognito: Bool
    private let readListContext: ReaderReadListContext?
    private let readerPresentation: ReaderPresentationManager
    private let onClose: (() -> Void)?

    @Environment(\.dismiss) private var dismiss
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.scenePhase) private var scenePhase

    @AppStorage("currentAccount") private var current: Current = .init()
    @AppStorage("epubPreferences") private var globalThemePreferences: EpubThemePreferences = .init()
    @AppStorage("epubRenderingEngine") private var renderingEngine: EpubRenderingEngine = .platformDefault
    @AppStorage("epubFlowStyle") private var epubFlowStyle: EpubFlowStyle = .paged
    @AppStorage("epubTapScrollPercentage") private var epubTapScrollPercentage: Double = AppConfig
      .epubTapScrollPercentage
    @AppStorage("epubPageTransitionStyle") private var epubPageTransitionStyle: PageTransitionStyle = .scroll
    @AppStorage("epubShowsStatusBarWhileReading") private var epubShowsStatusBarWhileReading: Bool = false
    @AppStorage("animateEpubTapTurns") private var animateEpubTapTurns: Bool = AppConfig.animateEpubTapTurns
    @AppStorage("epubOverlayPreferences") private var epubOverlayPreferences: EpubOverlayPreferences = AppConfig
      .epubOverlayPreferences
    @AppStorage("showKeyboardHelpOverlay") private var showKeyboardHelpOverlay: Bool = true
    @AppStorage("spaceKeyAction") private var spaceKeyAction: SpaceKeyAction = .toggleControls
    #if os(iOS)
      @AppStorage("volumeButtonPageTurnEnabled") private var volumeButtonPageTurnEnabled: Bool = false
    #endif

    @State private var viewModel: EpubReaderViewModel
    @State private var activeThemePreferences: EpubThemePreferences
    @State private var bookThemePreferences: EpubThemePreferences?
    // Captures `shouldShowControls` on the active → non-active scene-phase
    // transition (before the force-show below flips `showingControls`), so
    // the subsequent resume can decide whether to auto-hide the overlay or
    // leave it visible. See `handleScenePhaseChange(from:to:)`.
    @State private var wasShowingControlsBeforeBackground: Bool = false
    // Task that fades the resume-triggered overlay back to hidden after a
    // brief glance window. Reset on user interaction (location change) to act
    // as an idle timeout; cancelled on tap-toggle and reader close.
    @State private var autoHideAfterResumeTask: Task<Void, Never>?
    @State private var currentSeries: Series?
    @State private var currentBook: Book?
    @State private var showingSearchSheet = false
    @State private var searchModel = EpubSearchModel()
    @State private var showingChapterSheet = false
    @State private var showingBookmarksSheet = false
    @State private var showingThemeSheet = false
    @State private var showingSettingsSheet = false
    @State private var showingDetailSheet = false
    @State private var showingEndPage = false
    @State private var isScrubbing = false
    // Frozen per container size so toggling the status bar with the controls
    // never changes bar heights and re-paginates the chapter.
    @State private var barTopInset: CGFloat = 0
    @State private var barBottomInset: CGFloat = 0
    // Measured iOS overlay bar heights (always 0 on macOS), reserved inside
    // the full-bleed page surface so the text viewport matches the bars.
    @State private var topBarHeight: CGFloat = 0
    @State private var bottomBarHeight: CGFloat = 0
    @State private var keyboardHelpTimer: Timer?
    @State private var showKeyboardHelp = false

    private let logger = AppLogger(.reader)

    init(
      sessionID: UUID,
      book: Book,
      incognito: Bool = false,
      readListContext: ReaderReadListContext? = nil,
      readerPresentation: ReaderPresentationManager,
      onClose: (() -> Void)? = nil
    ) {
      self.sessionID = sessionID
      self.book = book
      self.incognito = incognito
      self.readListContext = readListContext
      self.readerPresentation = readerPresentation
      self.onClose = onClose
      _viewModel = State(initialValue: EpubReaderViewModel(incognito: incognito))
      _activeThemePreferences = State(initialValue: AppConfig.epubThemePreferences)
      _bookThemePreferences = State(initialValue: nil)
      _currentBook = State(initialValue: book)
    }

    private func closeReader() {
      cancelAutoHideAfterResume()
      logger.debug(
        "🚪 Closing EPUB reader for book \(handoffBookId), chapter=\(viewModel.currentChapterIndex), page=\(viewModel.currentPageIndex)"
      )
      if let onClose {
        onClose()
      } else {
        dismiss()
      }
    }

    private func handleScenePhaseChange(from oldPhase: ScenePhase, to newPhase: ScenePhase) {
      // Capture pre-background overlay state on the active → non-active edge,
      // BEFORE the force-show below flips `showingControls`. Tells the
      // subsequent resume whether to auto-hide the overlay or leave it
      // visible.
      if oldPhase == .active && newPhase != .active {
        wasShowingControlsBeforeBackground = autoHideAfterResumeTask == nil && shouldShowControls
        cancelAutoHideAfterResume()
      }

      // Force the overlay visible on every background → foreground cycle so
      // iOS's status-bar / safe-area state stays in a known configuration and
      // the dashboard inherits a clean safe-area on subsequent close. The
      // overlay flashing visible on every lock/unlock is what the auto-hide
      // below mitigates.
      if newPhase != .active || !shouldShowControls {
        viewModel.setControlsVisible(true, animated: false)
      }

      // On returning to .active: if pre-background was hidden, schedule a
      // brief auto-hide so the user gets a glance and the overlay fades back
      // to where it was.
      if oldPhase != .active, newPhase == .active, !wasShowingControlsBeforeBackground {
        scheduleAutoHideAfterResume()
      }

      #if os(iOS)
        // Flush in-flight read progress to the server before iOS suspends the app, so
        // the trailing pages of the reading session are not lost to URLSession cancellation.
        if newPhase == .background {
          readerPresentation.flushForBackgrounding()
        }
      #endif
    }

    /// Fade the overlay back to hidden after a brief glance window. Used only
    /// on the resume path when the user had the overlay hidden before going
    /// to background; preserves visible-overlay sessions untouched.
    private func scheduleAutoHideAfterResume() {
      autoHideAfterResumeTask?.cancel()
      autoHideAfterResumeTask = Task { @MainActor in
        try? await Task.sleep(for: .seconds(1))
        guard !Task.isCancelled else { return }
        viewModel.setControlsVisible(false)
        autoHideAfterResumeTask = nil
      }
    }

    private func cancelAutoHideAfterResume() {
      autoHideAfterResumeTask?.cancel()
      autoHideAfterResumeTask = nil
    }

    /// Restart the auto-hide timer if one is currently pending. Called from
    /// existing user-interaction observers (e.g., location changes) so the
    /// auto-hide acts as an idle timeout: interaction within the window
    /// resets the clock, and the overlay only fades when the user actually
    /// pauses.
    private func resetAutoHideAfterResumeIfPending() {
      guard autoHideAfterResumeTask != nil else { return }
      scheduleAutoHideAfterResume()
    }

    var shouldShowControls: Bool {
      guard viewModel.errorMessage == nil else { return true }
      guard !viewModel.isLoading else { return true }
      return viewModel.showsControls
    }

    private var shouldShowStatusBar: Bool {
      shouldShowControls || epubShowsStatusBarWhileReading
    }

    private var isPresentingModalSheet: Bool {
      var presenting =
        showingChapterSheet
        || showingBookmarksSheet
        || showingSearchSheet
        || showingThemeSheet
        || showingSettingsSheet
        || showingDetailSheet
      #if os(iOS)
        // The full-screen image viewer holds the keyboard/volume-key paging
        // gate shut for the same reason as the sheets: turning a page behind
        // it would be invisible.
        presenting = presenting || viewModel.viewingImage != nil
      #endif
      return presenting
    }

    private var isKeyboardCaptureEnabled: Bool {
      !isPresentingModalSheet
    }

    #if os(iOS)
      private var isPencilCaptureEnabled: Bool {
        isKeyboardCaptureEnabled
          && scenePhase == .active
          && viewModel.hasContent
          && viewModel.footnote == nil
          && !viewModel.translationPresenter.isPresented
      }

      private var isVolumeButtonCaptureEnabled: Bool {
        volumeButtonPageTurnEnabled
          && isKeyboardCaptureEnabled
          && scenePhase == .active
          && viewModel.hasContent
      }
    #endif

    private var handoffBookId: String {
      currentBook?.id ?? book.id
    }

    private var handoffTitle: String {
      currentBook?.metadata.title ?? book.metadata.title
    }

    private var isUsingBookPreferences: Bool {
      bookThemePreferences != nil
    }

    private var dismissGestureReadingDirection: ReadingDirection {
      switch epubFlowStyle {
      case .paged:
        return viewModel.publicationReadingProgression == .rtl ? .rtl : .ltr
      case .scrolled:
        return .webtoon
      }
    }

    private var readerTheme: ReaderTheme {
      activeThemePreferences.resolvedTheme(fallbackColorScheme: colorScheme)
    }

    private var readerColorScheme: ColorScheme {
      activeThemePreferences.resolvedColorScheme(fallbackColorScheme: colorScheme)
    }

    private var loadingCardFill: Color {
      switch readerTheme {
      case .white:
        return Color(.sRGB, white: 0.96, opacity: 1)
      case .black:
        return Color(.sRGB, white: 0.12, opacity: 1)
      case .lightQuiet:
        return Color(hex: "#F0F0F0") ?? readerTheme.backgroundColor
      case .darkQuiet:
        return Color(hex: "#2A2A2A") ?? readerTheme.backgroundColor
      case .lightSepia:
        return Color(hex: "#FAF4E4") ?? readerTheme.backgroundColor
      case .darkSepia:
        return Color(hex: "#44382D") ?? readerTheme.backgroundColor
      case .lightGreen:
        return Color(hex: "#D8F5DC") ?? readerTheme.backgroundColor
      case .darkGreen:
        return Color(hex: "#243324") ?? readerTheme.backgroundColor
      }
    }

    private var loadingContentColor: Color {
      readerTheme.textColor
    }

    private func updateHandoff() {
      let url = KomgaWebLinkBuilder.epubReader(
        serverURL: current.serverURL,
        bookId: handoffBookId,
        incognito: incognito
      )
      readerPresentation.updateHandoff(sessionID: sessionID, title: handoffTitle, url: url)
    }

    private func updateReaderLiveActivityProgress() {
      #if os(iOS)
        let progress = viewModel.currentLocation?.totalProgression ?? 0
        ReaderLiveActivityManager.shared.updateReadingProgress(progress)
      #endif
    }

    var body: some View {
      readerBody
        #if os(iOS)
          .statusBarHidden(!shouldShowStatusBar)
        #endif
        .task(id: book.id) {
          readerPresentation.registerFlushHandler(for: sessionID) {
            viewModel.flushProgress()
          }
          await loadBook()
        }
        .onAppear {
          updateHandoff()
          viewModel.applyPreferences(activeThemePreferences, colorScheme: readerColorScheme)
          #if os(macOS)
            configureReaderCommands()
          #endif
        }
        .onChange(of: currentBook) { _, newBook in
          if let newBook {
            readerPresentation.updatePresentedBook(sessionID: sessionID, book: newBook)
          }
          viewModel.updateBookTitle(newBook?.metadata.title ?? book.metadata.title)
          updateHandoff()
        }
        .onChange(of: epubOverlayPreferences, initial: true) { _, newValue in
          viewModel.overlayPreferences = newValue
        }
        .onChange(of: epubFlowStyle, initial: true) { _, newValue in
          viewModel.flowStyle = newValue
        }
        #if os(macOS)
          .onChange(of: readerCommandState) { _, newState in
            readerPresentation.updateReaderCommandState(newState)
          }
        #endif
        .onChange(of: viewModel.currentLocation) { _, _ in
          updateReaderLiveActivityProgress()
          // Treat location changes as user activity: if we're inside the post-
          // resume auto-hide window, restart the timer so the overlay stays
          // visible while the user is actively navigating and only fades after
          // a real pause.
          resetAutoHideAfterResumeIfPending()
        }
        .onChange(of: viewModel.hasContent) { oldValue, newValue in
          if !oldValue && newValue {
            triggerKeyboardHelp(timeout: 1.5)
          }
        }
        .onChange(of: showingEndPage) { _, newValue in
          guard newValue else { return }
          #if os(iOS)
            ReaderLiveActivityManager.shared.updateReadingProgress(1)
          #endif
        }
        .onChange(of: renderingEngine) { _, _ in
          viewModel.clearRenderingEngineOverride()
          viewModel.restoreSearchLocation()
        }
        .onChange(of: viewModel.renderingEngineOverride) { _, _ in viewModel.restoreSearchLocation() }
        .onChange(of: epubFlowStyle) { _, _ in viewModel.restoreSearchLocation() }
        .onChange(of: epubPageTransitionStyle) { _, _ in viewModel.restoreSearchLocation() }
        .onChange(of: activeThemePreferences) { _, newPrefs in
          viewModel.applyPreferences(
            newPrefs,
            colorScheme: newPrefs.resolvedColorScheme(fallbackColorScheme: colorScheme)
          )
        }
        .onChange(of: globalThemePreferences) { _, newPrefs in
          guard !isUsingBookPreferences else { return }
          activeThemePreferences = newPrefs
        }
        .onChange(of: colorScheme) { _, newScheme in
          let newReaderColorScheme = activeThemePreferences.resolvedColorScheme(
            fallbackColorScheme: newScheme
          )
          viewModel.applyPreferences(activeThemePreferences, colorScheme: newReaderColorScheme)
        }
        .onReceive(
          NotificationCenter.default.publisher(for: .fileDownloadProgress)
        ) { notification in
          viewModel.updateDownloadProgress(notification: notification)
        }
        .onReceive(NotificationCenter.default.publisher(for: .sseEventReceived)) { notification in
          guard let info = notification.userInfo?["info"] as? SSEEventInfo else { return }
          viewModel.handleSSEEvent(info)
        }
        .onReceive(NotificationCenter.default.publisher(for: .epubBookmarksDidChange)) { notification in
          viewModel.handleBookmarksDidChange(notification)
        }
        .onDisappear {
          logger.debug(
            "👋 EPUB reader disappeared for book \(handoffBookId), chapter=\(viewModel.currentChapterIndex), page=\(viewModel.currentPageIndex), hasLocation=\(viewModel.currentLocation != nil)"
          )
          #if os(macOS)
            keyboardHelpTimer?.invalidate()
          #endif
        }
        .onChange(of: scenePhase) { oldPhase, newPhase in
          handleScenePhaseChange(from: oldPhase, to: newPhase)
        }
        #if os(iOS)
          .readerDismissGesture(readingDirection: dismissGestureReadingDirection)
          .readerApplePencilInput(
            isEnabled: isPencilCaptureEnabled,
            onAction: handlePencilAction
          )
        #endif
        .background(
          KeyboardEventHandler(
            isEnabled: isKeyboardCaptureEnabled,
            commands: keyboardCommands,
            onKeyPress: handleKeyboardEvent
          )
        )
        #if os(iOS)
          .background(
            ReaderVolumeButtonHandler(
              isEnabled: isVolumeButtonCaptureEnabled,
              onVolumeUp: {
                handleVolumeButton(isVolumeUp: true)
              },
              onVolumeDown: {
                handleVolumeButton(isVolumeUp: false)
              }
            )
          )
        #endif
    }

    private var endPageRelationTitle: String? {
      if let readListContext {
        return readListContext.name
      }
      return currentSeries?.metadata.title
    }

    private func openAdjacentBook(_ adjacentBook: Book) {
      logger.debug(
        "📖 Opening adjacent book \(adjacentBook.id) from EPUB end page, flush current progress first"
      )
      viewModel.flushProgress()
      // present() closes the current reader session before opening the next book.
      readerPresentation.present(
        book: adjacentBook,
        incognito: incognito,
        readListContext: readListContext
      )
    }

    private func loadBook() async {
      viewModel.beginLoading()
      currentBook = book
      bookThemePreferences = nil
      activeThemePreferences = globalThemePreferences
      do {
        currentBook = try await SyncService.syncBook(bookId: book.id)
      } catch {
      }

      guard let activeBook = currentBook else {
        viewModel.errorMessage =
          AppErrorType.missingRequiredData(
            message: "Missing book metadata. Please try again."
          ).localizedDescription
        viewModel.loadingStage = .idle
        viewModel.isLoading = false
        return
      }

      let database = await DatabaseOperator.databaseIfConfigured()
      let savedThemePreferences = await database?.fetchBookEpubThemePreferences(bookId: activeBook.id)
      if !incognito {
        readerPresentation.trackVisitedBook(
          sessionID: sessionID,
          bookId: activeBook.id,
          seriesId: activeBook.seriesId
        )
      }
      bookThemePreferences = savedThemePreferences
      activeThemePreferences = savedThemePreferences ?? globalThemePreferences

      // Refresh WebPub manifest if online
      if !AppConfig.isOffline {
        do {
          let manifest = try await BookService.getBookWebPubManifest(bookId: activeBook.id)
          await database?.updateBookWebPubManifest(bookId: activeBook.id, manifest: manifest)
        } catch {
          // Silently fail - we'll use cached manifest
        }
      }

      var series = await database?.fetchSeries(id: activeBook.seriesId)
      if series == nil && !AppConfig.isOffline {
        do {
          series = try await SyncService.syncSeriesDetail(seriesId: activeBook.seriesId)
        } catch {
          // Silently fail
        }
      }
      if let series = series {
        currentSeries = series
      }

      await viewModel.load(
        book: activeBook,
        // Online manifests already carry the server's series reading direction;
        // only local manifests need the local series projection applied.
        seriesReadingDirection: AppConfig.current.isLocal ? series?.metadata.readingDirection : nil
      )
    }

    @ViewBuilder
    private var showsReaderControls: Bool {
      shouldShowControls && viewModel.hasContent && !viewModel.isLoading && viewModel.errorMessage == nil
    }

    private var readerBody: some View {
      GeometryReader { geometry in
        ZStack {
          #if os(iOS)
            Color.clear
              .onAppear {
                updateBarInsets(for: geometry)
              }
              .onChange(of: geometry.size) { _, _ in
                updateBarInsets(for: geometry)
              }
          #endif

          readerTheme.backgroundColor.readerIgnoresSafeArea()

          #if os(iOS)
            ZStack {
              readerContentArea(for: geometry.size)

              VStack(spacing: 0) {
                EpubReaderTopBar(
                  viewModel: viewModel,
                  incognito: incognito,
                  theme: readerTheme,
                  flowStyle: epubFlowStyle,
                  topInset: barTopInset,
                  showsControls: shouldShowControls,
                  isScrubbing: $isScrubbing,
                  onClose: closeReader
                )
                .onGeometryChange(for: CGFloat.self) {
                  $0.size.height
                } action: { newHeight in
                  topBarHeight = newHeight
                  syncChromeInsets()
                }

                Spacer(minLength: 0)

                EpubReaderBottomBar(
                  viewModel: viewModel,
                  theme: readerTheme,
                  bottomInset: barBottomInset,
                  showsControls: showsReaderControls,
                  showingSearchSheet: $showingSearchSheet,
                  showingChapterSheet: $showingChapterSheet,
                  showingBookmarksSheet: $showingBookmarksSheet,
                  showingThemeSheet: $showingThemeSheet,
                  showingSettingsSheet: $showingSettingsSheet,
                  showingDetailSheet: $showingDetailSheet,
                  isScrubbing: $isScrubbing
                )
                .onGeometryChange(for: CGFloat.self) {
                  $0.size.height
                } action: { newHeight in
                  bottomBarHeight = newHeight
                  syncChromeInsets()
                }
              }
            }
            .readerIgnoresSafeArea()
            .onChange(of: shouldShowControls) { _, visible in
              if !visible {
                isScrubbing = false
              }
            }
          #else
            readerContentArea(for: geometry.size)
          #endif

          if let footnote = viewModel.footnote {
            EpubFootnotePopupView(
              footnote: footnote,
              theme: readerTheme,
              onOpenLink: { url in viewModel.followFootnoteLink(url) },
              onOpenFullNote: { viewModel.revealFootnote(footnote) },
              onDismiss: { viewModel.dismissFootnote() }
            )
            .id(footnote.id)
          }

          keyboardHelpOverlay
        }
        .animation(.appCurve(0.24), value: viewModel.footnote)
        .sheet(isPresented: $showingSearchSheet) {
          EpubSearchSheetView(model: searchModel, chapters: viewModel.searchableChapters) { result in
            viewModel.goToSearchResult(result)
            showingSearchSheet = false
          }
        }
        .sheet(isPresented: $showingChapterSheet) {
          EpubTocSheetView(
            chapters: viewModel.tableOfContents,
            currentLink: currentChapterLink,
            goToChapter: { link in
              showingChapterSheet = false
              viewModel.goToChapter(link: link)
            }
          )
        }
        .sheet(isPresented: $showingBookmarksSheet) {
          EpubBookmarksSheetView(
            bookmarks: viewModel.bookmarks,
            currentBookmarkID: viewModel.currentBookmark?.id,
            goToBookmark: { bookmark in
              showingBookmarksSheet = false
              viewModel.goToBookmark(bookmark)
            },
            deleteBookmark: { bookmark in
              Task { await viewModel.deleteBookmark(bookmark) }
            }
          )
        }
        .sheet(isPresented: $showingThemeSheet) {
          NavigationStack {
            EpubThemePreferencesView(
              inSheet: true,
              bookId: currentBook?.id ?? book.id,
              hasBookThemePreferences: bookThemePreferences != nil,
              initialThemePreferences: activeThemePreferences,
              onThemePreferencesSaved: { newPreferences in
                activeThemePreferences = newPreferences
                bookThemePreferences = newPreferences
              },
              onThemePreferencesCleared: {
                activeThemePreferences = globalThemePreferences
                bookThemePreferences = nil
              }
            )
          }
        }
        .sheet(isPresented: $showingSettingsSheet) {
          EpubReaderSettingsView(inSheet: true)
        }
        .readerDetailSheet(
          isPresented: $showingDetailSheet,
          book: currentBook,
          series: currentSeries
        )
        #if os(iOS)
          .fullScreenCover(item: $viewModel.viewingImage) { target in
            EpubImageViewerView(target: target) {
              viewModel.viewingImage = nil
            }
          }
        #endif
      }
    }

    private func showEndPage() {
      guard !showingEndPage, viewModel.canFinishBook else { return }
      #if os(iOS)
        viewModel.closeImageViewer()
      #endif
      viewModel.syncEndProgression()
      showingEndPage = true
    }

    #if os(iOS)
      private func updateBarInsets(for geometry: GeometryProxy) {
        let top = geometry.safeAreaInsets.top
        let bottom = geometry.safeAreaInsets.bottom
        let effectiveTop: CGFloat
        if PlatformHelper.isPad {
          // iPad reports top == 0 while the status bar is hidden in reading
          // mode; keep the last visible top inset so revealing the controls
          // neither overlaps the status bar nor changes bar height.
          effectiveTop = !shouldShowStatusBar && top == 0 ? barTopInset : top
        } else {
          // Touch-ID phones report top == 0 while the status bar is hidden in
          // reading mode; keep a status-bar floor so revealing it with the
          // controls neither overlaps the clock nor changes bar height.
          effectiveTop = bottom == 0 ? max(top, 20) : top
        }
        if barTopInset != effectiveTop { barTopInset = effectiveTop }
        if barBottomInset != bottom { barBottomInset = bottom }
        syncChromeInsets()
      }

      private func syncChromeInsets() {
        viewModel.updateChromeInsets(
          top: topBarHeight,
          bottom: bottomBarHeight,
          labelTopPadding: max(8, barTopInset - 4),
          labelBottomPadding: max(8, barBottomInset - 4)
        )
      }
    #endif

    private func readerContentArea(for fallbackSize: CGSize) -> some View {
      contentView(for: fallbackSize, viewModel: viewModel)
        .overlay(alignment: .bottom) {
          if !viewModel.isLoading, let offer = viewModel.remoteProgressOffer {
            EpubRemoteProgressBanner(
              offer: offer,
              onJump: { viewModel.acceptRemoteProgression() },
              onIgnore: { viewModel.ignoreRemoteProgression() }
            )
            .disabled(viewModel.navigationRequest != nil)
            .padding(.bottom, bottomBarHeight)
          }
        }
        .onAppear {
          viewModel.updateViewport(size: fallbackSize)
        }
        .onGeometryChange(for: CGSize.self) {
          $0.size
        } action: { newSize in
          viewModel.updateViewport(size: newSize)
        }
        // Never interpolate the pagination viewport across chrome transition frames.
        .transaction { $0.animation = nil }
    }

    @ViewBuilder
    private func contentView(for size: CGSize, viewModel: EpubReaderViewModel) -> some View {
      Group {
        if showingEndPage {
          EpubEndPageView(
            bookTitle: currentBook?.metadata.title,
            preferences: activeThemePreferences,
            colorScheme: readerColorScheme,
            previousBook: viewModel.endPagePreviousBook,
            nextBook: viewModel.endPageNextBook,
            relationTitle: endPageRelationTitle,
            onOpenBook: { adjacentBook in
              openAdjacentBook(adjacentBook)
            },
            onReturn: {
              // Issue the semantic last-page request before remounting the reader,
              // so a relayout on the end page (rotation, resize) lands on the new
              // last page instead of committing a stale index that ends completion.
              if let lastPosition = viewModel.lastPagePosition() {
                viewModel.navigateToPage(chapterIndex: lastPosition.chapterIndex, pageIndex: -1)
              }
              showingEndPage = false
            },
            onClose: {
              closeReader()
            }
          )
          .padding(.top, topBarHeight)
          .padding(.bottom, bottomBarHeight)
          .task {
            await viewModel.loadEndPageAdjacentBooks(
              bookId: currentBook?.id ?? book.id,
              readListId: readListContext?.id
            )
          }
        } else {
          let showsReaderContent =
            viewModel.hasContent && !viewModel.isLoading && viewModel.errorMessage == nil

          ZStack {
            #if os(iOS)
              readerContent
                .readerLoadingContent(isVisible: showsReaderContent)
            #else
              if showsReaderContent {
                readerContent
                  .transition(ReaderLoadingTransition.content)
              }
            #endif

            if let error = viewModel.errorMessage, !viewModel.isLoading {
              ReaderUnavailableView(
                icon: AppIcon.loadError,
                title: "Failed to load media",
                message: error,
                onRetry: {
                  Task {
                    await loadBook()
                  }
                },
                onClose: closeReader
              )
              .padding(.top, topBarHeight)
              .padding(.bottom, bottomBarHeight)
              .transition(ReaderLoadingTransition.content)
            } else if !viewModel.isLoading && !viewModel.hasContent {
              ReaderUnavailableView(
                icon: "doc.questionmark",
                title: "No content available.",
                onClose: closeReader
              )
              .padding(.top, topBarHeight)
              .padding(.bottom, bottomBarHeight)
              .transition(ReaderLoadingTransition.content)
            }

            if viewModel.isLoading {
              ReaderLoadingView(
                title: loadingTitle,
                detail: loadingDetail,
                progress: loadingProgress,
                cardFill: loadingCardFill,
                contentColor: loadingContentColor
              )
              .padding(.top, topBarHeight)
              .padding(.bottom, bottomBarHeight)
              .readerLoadingOverlay()
            }
          }
          .animation(ReaderLoadingTransition.animation, value: viewModel.isLoading)
          .animation(ReaderLoadingTransition.animation, value: viewModel.errorMessage)
          .animation(ReaderLoadingTransition.animation, value: viewModel.hasContent)
        }
      }
    }

    #if os(macOS)
      @ViewBuilder
      private var macOSCoreTextContent: some View {
        switch epubFlowStyle {
        case .paged:
          // Cover/Fade/Refresh/Page Curl have no CoreText transition on macOS; they use CoreText paged.
          CoreTextPagedEpubView(
            viewModel: viewModel,
            preferences: activeThemePreferences,
            colorScheme: readerColorScheme,
            animatePageTransitions: animateEpubTapTurns,
            overlayPreferences: epubOverlayPreferences,
            showingControls: shouldShowControls,
            bookTitle: currentBook?.metadata.title,
            onCenterTap: {
              toggleControls()
            },
            onEndReached: showEndPage
          )
        case .scrolled:
          CoreTextScrolledEpubView(
            viewModel: viewModel,
            preferences: activeThemePreferences,
            colorScheme: readerColorScheme,
            tapScrollPercentage: epubTapScrollPercentage,
            animateTapTurns: animateEpubTapTurns,
            overlayPreferences: epubOverlayPreferences,
            showingControls: shouldShowControls,
            bookTitle: currentBook?.metadata.title,
            onCenterTap: {
              toggleControls()
            },
            onEndReached: showEndPage
          )
        }
      }
    #endif

    #if os(iOS)
      @ViewBuilder
      private var iOSCoreTextContent: some View {
        switch epubFlowStyle {
        case .paged:
          switch epubPageTransitionStyle {
          case .scroll, .fade:
            CoreTextPagedEpubView(
              viewModel: viewModel,
              preferences: activeThemePreferences,
              colorScheme: readerColorScheme,
              animatePageTransitions: animateEpubTapTurns,
              onEndReached: showEndPage
            ).readerIgnoresSafeArea()
          case .cover, .refresh:
            WebPubPagedCoverView(
              viewModel: viewModel,
              renderingEngine: .coreText,
              preferences: activeThemePreferences,
              colorScheme: readerColorScheme,
              animateTapTurns: animateEpubTapTurns,
              transitionKind: CoverTransitionKind(style: epubPageTransitionStyle),
              onEndReached: showEndPage
            ).readerIgnoresSafeArea()
          case .pageCurl:
            WebPubPagedCurlView(
              viewModel: viewModel,
              renderingEngine: .coreText,
              preferences: activeThemePreferences,
              colorScheme: readerColorScheme,
              animateTapTurns: animateEpubTapTurns,
              onEndReached: showEndPage
            ).readerIgnoresSafeArea()
          }
        case .scrolled:
          CoreTextScrolledEpubView(
            viewModel: viewModel,
            preferences: activeThemePreferences,
            colorScheme: readerColorScheme,
            tapScrollPercentage: epubTapScrollPercentage,
            animateTapTurns: animateEpubTapTurns,
            onEndReached: showEndPage
          ).readerIgnoresSafeArea()
        }
      }
    #endif

    @ViewBuilder
    private var readerContent: some View {
      #if os(macOS)
        if (viewModel.renderingEngineOverride ?? renderingEngine) == .coreText {
          macOSCoreTextContent
            .modifier(CoreTextTranslationModifier(presenter: viewModel.translationPresenter))
        } else {
          switch epubFlowStyle {
          case .paged:
            switch epubPageTransitionStyle {
            case .cover:
              WebPubPagedCoverView(
                viewModel: viewModel,
                preferences: activeThemePreferences,
                colorScheme: readerColorScheme,
                animateTapTurns: animateEpubTapTurns,
                overlayPreferences: epubOverlayPreferences,
                showingControls: shouldShowControls,
                bookTitle: currentBook?.metadata.title,
                onCenterTap: {
                  toggleControls()
                },
                onEndReached: showEndPage
              )
            // Fade and refresh are DIVINA-only; EPUB falls back to its default paged scroll.
            case .scroll, .fade, .refresh, .pageCurl:
              WebPubPagedScrollView(
                viewModel: viewModel,
                animatePageTransitions: animateEpubTapTurns,
                preferences: activeThemePreferences,
                colorScheme: readerColorScheme,
                overlayPreferences: epubOverlayPreferences,
                showingControls: shouldShowControls,
                bookTitle: currentBook?.metadata.title,
                onCenterTap: {
                  toggleControls()
                },
                onEndReached: showEndPage
              )
            }
          case .scrolled:
            WebPubScrolledView(
              viewModel: viewModel,
              preferences: activeThemePreferences,
              colorScheme: readerColorScheme,
              tapScrollPercentage: epubTapScrollPercentage,
              animateTapTurns: animateEpubTapTurns,
              overlayPreferences: epubOverlayPreferences,
              showingControls: shouldShowControls,
              bookTitle: currentBook?.metadata.title,
              onCenterTap: {
                toggleControls()
              },
              onEndReached: showEndPage
            )
          }
        }
      #else
        if (viewModel.renderingEngineOverride ?? renderingEngine) == .coreText {
          iOSCoreTextContent
            .modifier(CoreTextTranslationModifier(presenter: viewModel.translationPresenter))
        } else {
          switch epubFlowStyle {
          case .paged:
            switch epubPageTransitionStyle {
            case .scroll, .fade:
              WebPubPagedScrollView(
                viewModel: viewModel,
                animatePageTransitions: animateEpubTapTurns,
                preferences: activeThemePreferences,
                colorScheme: readerColorScheme,
                onEndReached: showEndPage
              ).readerIgnoresSafeArea()
            case .cover, .refresh:
              WebPubPagedCoverView(
                viewModel: viewModel,
                preferences: activeThemePreferences,
                colorScheme: readerColorScheme,
                animateTapTurns: animateEpubTapTurns,
                transitionKind: CoverTransitionKind(style: epubPageTransitionStyle),
                onEndReached: showEndPage
              ).readerIgnoresSafeArea()
            case .pageCurl:
              WebPubPagedCurlView(
                viewModel: viewModel,
                preferences: activeThemePreferences,
                colorScheme: readerColorScheme,
                animateTapTurns: animateEpubTapTurns,
                onEndReached: showEndPage
              ).readerIgnoresSafeArea()
            }
          case .scrolled:
            WebPubScrolledView(
              viewModel: viewModel,
              preferences: activeThemePreferences,
              colorScheme: readerColorScheme,
              tapScrollPercentage: epubTapScrollPercentage,
              animateTapTurns: animateEpubTapTurns,
              onEndReached: showEndPage
            ).readerIgnoresSafeArea()
          }
        }
      #endif
    }

    private var loadingTitle: String {
      switch viewModel.loadingStage {
      case .fetchingMetadata:
        return String(localized: "Fetching book info...")
      case .downloading:
        return String(localized: "Downloading book...")
      case .finalizingOfflineDownload:
        return String(localized: "Finalizing offline EPUB...")
      case .preparingOfflineResources:
        return String(localized: "Preparing offline EPUB...")
      case .preparingReader:
        return String(localized: "Preparing reader...")
      case .paginating:
        return String(localized: "Paginating chapters...")
      case .idle:
        return String(localized: "Loading...")
      }
    }

    private var loadingProgress: Double? {
      switch viewModel.loadingStage {
      case .downloading:
        if let expectedBytes = viewModel.downloadBytesExpected, expectedBytes > 0 {
          return viewModel.downloadProgress
        }

        return viewModel.downloadProgress > 0 ? viewModel.downloadProgress : nil
      case .finalizingOfflineDownload, .preparingOfflineResources, .preparingReader, .paginating:
        return ReaderLoadingProgress.complete
      case .fetchingMetadata, .idle:
        return nil
      }
    }

    private var loadingDetail: String {
      switch viewModel.loadingStage {
      case .fetchingMetadata:
        return String(localized: "Fetching book metadata")
      case .downloading:
        guard viewModel.downloadBytesReceived > 0 else {
          return String(localized: "Downloading book content")
        }
        let formatter = ByteCountFormatter()
        formatter.countStyle = .file
        let received = formatter.string(fromByteCount: viewModel.downloadBytesReceived)
        if let expectedBytes = viewModel.downloadBytesExpected, expectedBytes > 0 {
          let total = formatter.string(fromByteCount: expectedBytes)
          return "\(received) / \(total)"
        }
        return received
      case .finalizingOfflineDownload:
        return String(localized: "Saving downloaded EPUB for offline reading")
      case .preparingOfflineResources:
        return String(localized: "Extracting reader resources from downloaded EPUB")
      case .preparingReader:
        return String(localized: "Preparing reader view")
      case .paginating:
        return String(localized: "Calculating chapter pages")
      case .idle:
        return String(localized: "Loading...")
      }
    }

    private func toggleFullscreenIfSupported() -> Bool {
      #if os(macOS)
        if let window = NSApplication.shared.keyWindow {
          window.toggleFullScreen(nil)
          return true
        }
      #endif
      return false
    }

    private var supportsFullscreenToggle: Bool {
      #if os(macOS)
        true
      #else
        false
      #endif
    }

    private var currentChapterLink: WebPubLink? {
      guard let currentLocation = viewModel.currentLocation else {
        return nil
      }
      return findLink(href: currentLocation.href, in: viewModel.tableOfContents)
    }

    private func findLink(href: String, in links: [WebPubLink]) -> WebPubLink? {
      for link in links {
        if link.href == href {
          return link
        }
        if let children = link.children, let found = findLink(href: href, in: children) {
          return found
        }
      }
      return nil
    }

    private var isAtLastEpubPage: Bool {
      guard let lastPosition = viewModel.lastPagePosition() else { return false }
      return viewModel.currentChapterIndex == lastPosition.chapterIndex
        && viewModel.currentPageIndex >= lastPosition.pageIndex
    }

    private func toggleControls() {
      cancelAutoHideAfterResume()
      viewModel.toggleControls()
    }

    private func goToNextEpubPage() {
      viewModel.setControlsVisible(false)
      if isAtLastEpubPage {
        showEndPage()
        return
      }
      viewModel.goToNextPage()
    }

    private func goToPreviousEpubPage() {
      viewModel.setControlsVisible(false)
      viewModel.goToPreviousPage()
    }

    private var keyboardCommands: [ReaderKeyboardCommand] {
      var commands = [
        ReaderKeyboardCommand(
          title: "Keyboard Shortcuts",
          event: ReaderKeyboardEvent(key: .slash, modifiers: [.command])
        )
      ]

      if viewModel.hasContent {
        commands.append(
          ReaderKeyboardCommand(title: "Search in Book", event: ReaderKeyboardEvent(key: .f, modifiers: [.command])))
      }

      if !viewModel.tableOfContents.isEmpty {
        commands.append(
          ReaderKeyboardCommand(
            title: "Table of Contents",
            event: ReaderKeyboardEvent(key: .t, modifiers: [.command])
          )
        )
      }

      return commands
    }

    #if os(macOS)
      private var readerCommandState: ReaderCommandState {
        ReaderCommandState(
          isActive: true,
          supportsReaderSettings: true,
          supportsBookDetails: currentBook != nil && currentSeries != nil,
          hasPages: viewModel.hasContent,
          hasTableOfContents: !viewModel.tableOfContents.isEmpty,
          supportsPageJump: false,
          supportsBookNavigation: false,
          canOpenPreviousBook: false,
          canOpenNextBook: false,
          readingDirection: dismissGestureReadingDirection,
          availableReadingDirections: [],
          pageLayout: .single,
          soloCoverPage: false,
          pageSoloActions: [],
          splitWidePageMode: .none,
          supportsSearch: true,
          canSearch: viewModel.hasContent,
          supportsReadingDirectionSelection: false,
          supportsPageLayoutSelection: false,
          supportsDualPageOptions: false,
          supportsSplitWidePageMode: false,
          canReturnToPreviousPosition: viewModel.canReturnToPreviousPosition,
          supportsBookmarks: !incognito,
          canToggleBookmark: viewModel.canToggleBookmark,
          isCurrentPositionBookmarked: viewModel.isCurrentPositionBookmarked
        )
      }
    #endif

    private var keyboardHelpOverlay: some View {
      KeyboardHelpOverlay(
        readingDirection: dismissGestureReadingDirection,
        hasTOC: !viewModel.tableOfContents.isEmpty,
        supportsFullscreenToggle: supportsFullscreenToggle,
        supportsLiveText: false,
        supportsJumpToPage: false,
        supportsToggleControls: true,
        hasNextBook: false,
        spaceKeyAction: spaceKeyAction,
        onDismiss: {
          hideKeyboardHelp()
        }
      )
      .opacity(showKeyboardHelp ? 1.0 : 0.0)
      .allowsHitTesting(showKeyboardHelp)
      .accessibilityHidden(!showKeyboardHelp)
      .animation(.appCurve(), value: showKeyboardHelp)
    }

    #if os(macOS)
      private func configureReaderCommands() {
        readerPresentation.configureReaderCommands(
          state: readerCommandState,
          handlers: ReaderCommandHandlers(
            showReaderSettings: {
              showingSettingsSheet = true
            },
            showBookDetails: {
              if currentBook != nil && currentSeries != nil {
                showingDetailSheet = true
              }
            },
            showTableOfContents: {
              if !viewModel.tableOfContents.isEmpty {
                showingChapterSheet = true
              }
            },
            showPageJump: {},
            showSearch: { showingSearchSheet = true },
            showBookNavigation: {},
            setReadingDirection: { _ in },
            setPageLayout: { _ in },
            toggleSoloCoverPage: {},
            toggleSoloPage: { _ in },
            sharePage: { _ in },
            setRotation: { _ in },
            setSplitWidePageMode: { _ in },
            toggleContinuousScroll: {},
            toggleMangaTranslation: {},
            showMangaTranslationSettings: {},
            returnToPreviousPosition: {
              viewModel.returnToPreviousPosition()
            },
            toggleBookmark: {
              Task { await viewModel.toggleBookmark() }
            },
            showBookmarks: { showingBookmarksSheet = true }
          )
        )
      }
    #endif

    #if os(iOS)
      private func handlePencilAction(_ action: ReaderPencilAction) {
        guard isPencilCaptureEnabled else { return }
        switch action {
        case .off:
          break
        case .nextPage:
          goToNextEpubPage()
        case .previousPage:
          goToPreviousEpubPage()
        case .toggleControls:
          toggleControls()
        case .showTableOfContents:
          if !viewModel.tableOfContents.isEmpty { showingChapterSheet = true }
        case .showPageJump:
          break
        }
      }
    #endif

    private func handleKeyboardEvent(_ event: ReaderKeyboardEvent) -> Bool {
      if event.matches(.escape) {
        if viewModel.footnote != nil {
          viewModel.dismissFootnote()
        } else {
          closeReader()
        }
        return true
      }

      if event.matches(.slash, modifiers: [.shift])
        || event.matches(.slash, modifiers: [.command])
        || event.matches(.h)
      {
        toggleKeyboardHelpManually()
        return true
      }

      if event.matches(.returnOrEnter) {
        return toggleFullscreenIfSupported()
      }

      if event.matches(.space) {
        switch spaceKeyAction {
        case .toggleControls:
          toggleControls()
        case .nextPage:
          guard viewModel.hasContent else { return false }
          goToNextEpubPage()
        }
        return true
      }

      if event.matches(.f, modifiers: [.command]), viewModel.hasContent {
        showingSearchSheet = true
        return true
      }

      if event.matches(.t, modifiers: [.command]) {
        if !viewModel.tableOfContents.isEmpty {
          showingChapterSheet = true
        }
        return true
      }

      guard !event.hasSystemModifiers else { return false }

      if event.matches(.c) {
        toggleControls()
        return true
      }

      if event.matches(.t) {
        if !viewModel.tableOfContents.isEmpty {
          showingChapterSheet = true
        }
        return true
      }

      guard viewModel.hasContent else { return false }

      switch dismissGestureReadingDirection {
      case .ltr:
        switch event.key {
        case .rightArrow:
          goToNextEpubPage()
          return true
        case .leftArrow:
          goToPreviousEpubPage()
          return true
        default:
          return false
        }
      case .rtl:
        switch event.key {
        case .leftArrow:
          goToNextEpubPage()
          return true
        case .rightArrow:
          goToPreviousEpubPage()
          return true
        default:
          return false
        }
      case .vertical, .webtoon:
        switch event.key {
        case .downArrow:
          goToNextEpubPage()
          return true
        case .upArrow:
          goToPreviousEpubPage()
          return true
        default:
          return false
        }
      }
    }

    private func hideKeyboardHelp() {
      keyboardHelpTimer?.invalidate()
      keyboardHelpTimer = nil
      showKeyboardHelp = false
    }

    private func toggleKeyboardHelpManually() {
      keyboardHelpTimer?.invalidate()
      keyboardHelpTimer = nil
      showKeyboardHelp.toggle()
    }

    #if os(iOS)
      private func handleVolumeButton(isVolumeUp: Bool) {
        guard isVolumeButtonCaptureEnabled else { return }
        switch dismissGestureReadingDirection {
        case .ltr, .vertical, .webtoon:
          if isVolumeUp {
            goToNextEpubPage()
          } else {
            goToPreviousEpubPage()
          }
        case .rtl:
          if isVolumeUp {
            goToPreviousEpubPage()
          } else {
            goToNextEpubPage()
          }
        }
      }
    #endif

    private func triggerKeyboardHelp(timeout: TimeInterval) {
      keyboardHelpTimer?.invalidate()
      guard showKeyboardHelpOverlay, viewModel.hasContent else { return }
      guard ReaderKeyboardAvailability.shouldAutoShowKeyboardHelp else { return }
      DispatchQueue.main.asyncAfter(deadline: .now() + timeout) {
        self.showKeyboardHelp = true
        self.keyboardHelpTimer = Timer.scheduledTimer(withTimeInterval: 2.5, repeats: false) { _ in
          Task { @MainActor in
            self.hideKeyboardHelp()
          }
        }
      }
    }
  }
#endif
