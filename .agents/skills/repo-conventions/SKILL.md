---
name: repo-conventions
description: KMReader subsystem rules and invariants — reader state, progress sync, offline downloads and caching, local mode, GRDB migrations, SSE, browse/dashboard, detail pages, and platform UI placement. Load when working on the reader, sync/offline/local libraries, the GRDB schema, SSE, dashboard, browse/search, detail pages, or platform-specific UI.
---

# Repo Conventions

Subsystem boundaries, ownership rules, and invariants for KMReader. `AGENTS.md` holds repo-wide rules; this file holds per-subsystem rules that PRs are reviewed against.

- Record **rules, ownership, and invariants** — what must hold and where a responsibility lives. Read the code for how it is implemented.
- Do not record implementation walkthroughs, internal helper inventories, algorithm step lists, or styling constants (fonts, paddings, sizes, scales, opacities); those belong in code and `LayoutConfig`.
- Update the relevant rule in the same change when a lifetime, ownership, persistence, navigation, reader-mode, or UI-placement boundary changes (`AGENTS.md` rule 18).

## Reader

### Settings, Position & Spreads

- `ReaderSettingsSheet` is DIVINA-only and holds persisted DIVINA preferences only; session-only options (such as page rotation) belong in the reader controls or platform command menu. Rotation is session-only and paged DIVINA only, never Webtoon.
- Settings shared by all readers (DIVINA, EPUB, PDF) live in `ReaderPreferencesView` (`SettingsSection.reading`), never in `ReaderSettingsSheet`.
- `ReaderViewModel` owns the committed semantic position (`ReaderViewItem` + focused `ReaderPageID`).
- On-device books (Local Mode or already downloaded) are always readable regardless of server roles. Online `BookReaderView` checks `canDownload(_ kind:)` before mounting an engine (after deleted / media-not-ready / unsupported-platform checks): native EPUB/PDF need `canDownloadOffline` (they render only local files), while DIVINA follows `capabilities.shouldDownloadBeforeReading(preferOfflineFirst:kind:)` for both the current book and the next segment (download-first when offline-first is on, streaming when `canStreamPages` allows it, and download-first as fallback when streaming is not granted, since seamless cross-book turns do not re-run `loadPages`). Previous segments never trigger background downloads; they read local files when present or stream when permitted. Lacking the required role for an undownloaded book renders `ReaderUnavailableView` without issuing requests.
- `navigationTarget` is reserved for explicit navigation commands; rebuilds restore from the committed position and adapter snapshots, never synthesize commands.
- A later interactive commit supersedes any restoration anchor; a command resolving to the current position clears `navigationTarget` synchronously before committing.
- Seamless cross-book navigation treats the committed `ReaderPositionAnchor` as the source of truth: `.end` items retain their segment's final `ReaderPageID`, `currentBook` follows the segment, and `currentBookId` remains the whole-book load anchor.
- Split wide pages keep their committed side across rebuilds via `ReaderPositionAnchor.preferredSplitPart` / `ReaderViewItem.preferredSplitPart(preserving:)`.
- Page orientation for pairing and wide-page splitting uses display-oriented pixel dimensions (`ImageDecodeHelper.displayPixelSize`, where EXIF orientations 5–8 swap axes); square pages count as portrait, and pages with missing or invalid dimensions neither split nor pair.
- Whole-spread panning is opt-in only when Split Wide Pages is Scroll on iOS (`ReaderViewModel.keepsSplitSpreadsWhole`); every other mode and platform pages through split halves. Engines build `WholeSpreadPresentation` from their own mode, never the view model's dual flag.
- Whole spreads keep their resting edge across item, viewport, and content-size rebuilds.
- Whole-spread paged steps go through `ReaderViewModel.requestPagedStep(offset:)`: pan to the edge being exited first, land on the end edge when stepping back onto a spread, chain from an in-flight target, and turn directly while zoomed.
- Whole-spread swipes pan freely; a page turn requires a new drag from the far edge, and tap zones wait for the page pan to fail.
- Both paged hosts share `PageScrollController` for spread placement, panning, and resting-edge reporting; hosts report a resting edge only while showing the committed page.

### Page Preparation & DIVINA Pipeline

- `ReaderPageLoadScheduler` decodes bitmaps via ImageIO under a short-edge pixel budget with zoom headroom.
- Originals on disk are never rewritten; Share exports original pixels (`ReaderViewModel.originalPageImage`), and animated posters decode at full size.
- Displayed-page preparation order is fixed: rotate, border-crop the whole page, then split halves. Never border-crop an individual split half.
- `ReaderContentService` performs DIVINA I/O and returns values without writing observable state; `ReaderViewItemGenerator` is a pure algorithm.
- `ReaderViewModel.regenerateViewState` applies generator output, restores the committed position, and only then syncs the page scheduler and manga translation; segment preloads also recapture the committed anchor after awaits.
- DIVINA page load failures are typed `ReaderPageLoadFailure` values in `ReaderPageLoadScheduler` (cancellation is not failure), surfaced through page-presentation invalidation and retried only via `ReaderViewModel.retryImageLoad`. Failure reason text comes from the load pipeline; view code never invents its own.
- `ReaderViewModel.nextBookOfflineState` and `remainingUnreadCount(forSegmentBookId:)` update end-page/footer UI through the page-presentation invalidation channel.
- The end-page offline status row keeps a constant-height alpha-toggled slot (collapsed in streaming mode); the next-segment preload trigger distance must stay ahead of the download.
- The remaining-unread line renders only in a series context (never read-list context) and only while the count is positive.
- The DIVINA book-navigation sheet opens from the controls menu and macOS Reader menu, lists the full series/read list in adjacent-book order, and dismisses without reloading when the current row is picked; `N` stays a direct next-book shortcut.

### Curl, Cover & EPUB Engines

- Page Curl and Cover adapters never publish a position while mounting or dismantling, and cross update/rotation/teardown boundaries by stable item identity, never array indices or view tags. CoreText paged page controllers carry their layout generation, and data-source/transition callbacks ignore controllers from superseded generations; never replace a `UIPageViewController` scroll view's delegate (hook its pan gesture recognizer instead).
- Programmatic turns keep their `setViewControllers` completion authoritative; `willTransitionTo` must not invalidate the in-flight transition token, and programmatic turns never land while a pan is active.
- Cover/Fade adapters never finalize a turn across an item-list rebuild; `teardown()` invalidates tokens, and a viewport size change cancels an in-flight drag.
- Fade and Refresh are in-place blends on the Cover deck (`CoverTransitionKind`): one 0...1 progress drives the incoming slot's alpha (Fade) or its `PageRefreshSweepView` sweep (Refresh). The coordinator alone attaches/detaches the refresh mask, only on the blend target slot; the sweep enters from the edge the page would slide in from. EPUB Cover runs Refresh on its existing snapshot session instead: the outgoing snapshot stays on top with a `.concealOutgoing` `PageRefreshSweepView` mask over the already-turned live page; each session owns its sweep (a cancelled overlay outlives its session while scrolling back), and every exit path detaches the mask before dropping the overlay. Refresh is iOS-only for now (Divina macOS renders a stray value as Fade; EPUB macOS falls back to paged scroll).
- Idle Cover/Fade/Refresh neighbor slots stay composited underneath the front slot (never `isHidden` or `alpha = 0` at rest) and receive page invalidations regardless of `isHidden`; the coordinator alone owns slot `isHidden` and `alpha`, only the active front slot is interactive or exposed to accessibility, and macOS `hitTest` returns `nil` for inactive slots.
- EPUB paged modes run one live `EpubPageViewController` per chapter (bounded neighbor preloads), never one per page; curl and cover keep distinct mounting/transition coordinators.
- EPUB resource preparation validates every spine item against the extracted files before deleting the source archive.
- Reader startup trusts that preparation boundary: it never scans files or queries download state per chapter.
- WebView EPUB adapters handle both provisional and committed load failures, accept only their current `WKNavigation`, and route failures through the view model to the recovery screen.
- `epubRenderingEngine` defaults to `.coreText` on iOS; macOS uses WebView only. Unsupported CoreText EPUB features surface an error rather than silently falling back; the error offers an explicit opt-in to WebView that sets the session-only `EpubReaderViewModel.renderingEngineOverride` (never the global setting) and is cleared when the global engine changes.
- CoreText paged two-column spreads are composed host-side (`CoreTextEpubSpreadBuilder`) by pairing half-width single-column `BrowserLayoutSession` pages using the same auto-column width threshold as WebView; YueduCoreText stays single-column, and vertical-writing and scrolled CoreText modes never pair columns.
- Both EPUB engines share `EpubReaderViewModel`'s committed chapter/page. Renderers report through `EpubPageViewController` and never write the view model or commit transitions directly. Shared chapter hosts lay out their inset container before sampling the renderer viewport so Curl pages never mount at zero size.
- Converting a saved EPUB position to Float never moves it onto the previous page. Legacy WebPub path lookup is retained only as compatibility debt (`AGENTS.md` rule 17) for books extracted by older app versions.
- Engine, theme, or viewport changes restore the saved position, and only the latest layout generation may commit.
- `CoreTextEpubLayoutOperation` is created per reload and shared only within that reload's pipelines; no global layout session is shared. Resource I/O, parsing, cascade, and pagination run off the main thread: paged chapters through `BrowserPageLayoutOwner`, horizontal scrolled chapters incrementally per viewport through `BrowserViewportLayoutOwner` (re-anchoring the scroll offset by source UTF-16 offset when estimates refine), and vertical scrolled chapters as an off-main-thread continuous document. Scrolled surfaces paint through a viewport-bounded canvas, never a full-chapter backing store.
- CoreText layout starts only after the chapter view is attached to a window with final safe-area geometry, and reapplies saved anchors across geometry changes until explicit user navigation.
- EPUB scrubbing emits haptics only at gesture activation and release (plus VoiceOver discrete adjustments), never on continuous preview changes.

### EPUB Navigation, Chrome & Pagination

- `EpubReaderViewModel` owns one immutable `EpubNavigationRequest`; cached/placeholder page counts never finish a request.
- Only measured content landings commit; loading states, provisional chapter-start callbacks, and error pages never commit position or record progress. Error pages finish the request without lifting remote-restoration suppression.
- Renderers own measurement, hosts own destination resolution, and Cover/Curl coordinators own mounting/transitions. Coordinators never clear semantic destination flags or acknowledge a command separately from its landing.
- Adapters retain one typed destination enum (never separate flags) and validate navigation identity plus layout generation before committing; unresolved semantic destinations never animate a guessed page.
- `prepareTurnTarget` sets `.page(subPageIndex)` for explicit page turns so a stale `.fraction` cannot re-resolve and loop; programmatic turns keep semantic requests until their measured landing, and cancelled gestures never cancel restoration.
- Device positions (`epub_local_positions`) take precedence over the remote locator cache (`epubProgressionRaw`); remote refresh and offline sync never write device positions.
- Automatic remote restoration is allowed only on the first load without a saved position. Later opens run one remote check (no retry loop): a newer restorable remote position surfaces `EpubRemoteProgressBanner` (Jump / Ignore; its close button means Ignore), which never auto-dismisses, never changes pagination geometry, and disables its actions while navigation is pending; uploads stay held until the reader chooses. Any other outcome, including a failed check, resumes uploads exactly like an offline open (Komga rejects stale writes with 409, so only genuinely newer local reading wins); a failure shows a transient toast unless the app is already offline, whose own toast covers it.
- Unmapped remote positions must never restore as page zero; held local positions persist with `needs_upload` and release later without changing their timestamp.
- Chapter identity uses canonical `EpubResourceScheme` URLs, never raw file URLs or basename suffixes; split spine items without their own TOC entry inherit the nearest preceding chapter title.
- `positionBackStack` is the single back stack: seeks, TOC picks, bookmark picks, and link jumps push the committed origin; ordinary page turns and same-page releases never push, and popping never re-pushes.
- All WebView and CoreText link taps funnel through `navigateToURL`; footnote detection probes the link *target* (`EpubFootnoteExtractor`) so cross-references and TOC anchors still jump.
- Footnote previews are native (never page-JS), dismiss on Escape before closing the reader, and dismiss on any committed landing. A target inside a note collection previews only its own item, not the whole collection; failed image inlining marks the preview truncated while keeping Open Full Note reachable.
- New navigation, a committed position change, dismissal, or a newer fragment tap cancels an in-flight footnote probe; duplicate same-position landings do not.
- Theme changes restore publisher inline styles before applying overrides, and each injection replaces its own event listeners.
- EPUB `publicationReadingProgression` prefers the series' `readingDirection` (matching Komga's WebPub manifest) and falls back to the book manifest's `readingProgression`.
- Real single-page content and reused CoreText layouts still report measured landings even when the page index is unchanged. Cross-chapter fragment navigation applies both when pagination becomes ready and when an already-paginated host becomes current; link commands stay in the view model until their landing commits, and missing link anchors fall back to chapter start.
- EPUB end-page continuation resolves through `ReaderContentService.resolveAdjacentBooks` with the same skip-read rules as other readers, discarding stale or cancelled results.
- Neighbor preloads never consume link commands for an inactive chapter; continuous WebView and native scrolled readers share one inverse page-offset mapping (`EpubScrollPagination`).
- On iOS, `EpubReaderViewModel` owns `showsControls`, and iOS EPUB engines take no `onCenterTap` closure. EPUB chrome overlays a full-bleed pagination viewport and never resizes it on toggle; while controls are visible, page taps only dismiss them, and drags/hardware turns auto-hide them. macOS keeps its native overlay and `onCenterTap`; reader sheets stay on `EpubReaderView`.
- Never put `.iPadIgnoresSafeArea()` on `EpubReaderView.body`; freeze bar safe-area insets per container size so `.statusBarHidden` toggles never change bar height or re-paginate.
- Running header/footer labels live on the page surface; only the running header/footer is customizable (controls header/footer stay fixed).
- Native ready handlers never synthesize positions; a provisional page count of one never rewrites a command to page zero; negative page indexes are never committed.
- `EpubProgressScrubberView` displays page-start `totalSeekFraction` while persisted completion percentages keep their existing semantics. It shares one seek-target resolver for preview and landing, tracks drags 1:1 without implicit animation, and never changes the controls bar height when expanded. Releasing inside the current page's band creates no request or back-stack push.
- Measured EPUB page counts persist per viewport/preferences/theme in `page-counts.json` in the offline WebPub root; preference cache keys are precomputed so scrubbing never re-serializes theme JSON per chapter per frame. Cancelled sessions never publish text weights into another load, spine hrefs are indexed once at startup, and scrub boundaries never walk the whole book per tick.
- `chapterPageCounts` keeps its measured-or-1 contract so navigation and neighbor preloading never consume estimates.
- Paged and scrolled WebView pagination must wait for in-flight images (`fullExtentGuardScript`) before finalizing any extent-dependent destination (last page, any page target past page 0, fraction, fragment), and must ignore callbacks from superseded script invocations.

### EPUB Search, Contents & Error Surfaces

- `EpubSearchModel` is session-scoped, publishes results at most 10 Hz with a final flush, and performs literal case-folded/decomposed substring matching. Cancelled or superseded queries never append results; chapter read failures stay visible alongside partial results.
- Search picks and text anchors resolve against source geometry; missing text anchors finish at chapter start with a visible error.
- A committed search locator is reissued across relayouts without pushing another back-stack entry; new navigation or page movement releases it. The search sheet suspends keyboard and volume paging like other reader sheets.
- EPUB contents and bookmarks use separate sheets and separate menu entries; the current-chapter marker is a dot, never a bookmark glyph.
- Bookmark toggle and delete go through the view model (no view touches the database); macOS exposes Add/Remove Bookmark and Return to Previous Position through `ReaderCommandState`, omitting the bookmark command in incognito.
- `ScrollReaderEngine` restores anchors strictly by page identity (`ReaderPositionAnchor`), never positional substitution.
- Book-level reader failures render `ReaderUnavailableView`. CoreText chapter-level failures render an in-chapter `CoreTextChapterErrorView` as a single placeholder page that emits no progress and re-lays out when revisited.
- CoreText text-selection dismissal never turns the page or opens a link; page turns, reloads, chapter errors, and window detach clear the selection, and image long-press takes precedence. While selected, `CoreTextSelectableView` is first responder and `KeyboardHandlerView` holds off reclaiming focus until `.readerTextSelectionDidDismiss` (Escape clears the selection and returns focus).

### Next Book, Read Lists & Reader Input

- Online next-book order follows the server's `/next` response with no client parameter or preference; the previous book always uses plain order, and Komga servers count `skipReadOnNext` as off.
- Offline and local continue-reading apply the server's `skipReadOnNext` rule via `Collection.nextToRead(after:isRead:)`; an appended next segment records the book it follows as its previous book.
- Read-list continuation is opt-in (`readListContinuationEnabled`); an explicit read-list context always wins, and non-incognito sessions record the entry point only while the setting is on.
- Volume-button page turns are iOS-only and opt-in in `ReaderPreferencesView`, active only while foregrounded with content ready and no sheet/context menu presented.
- Volume capture uses a non-interrupting audio session (`.mixWithOthers` / `.notifyOthersOnDeactivation`) with non-blocking async activation; volume up steps forward in reading order (RTL-aware) through the reader's normal navigation path. Verify on a physical device (`MPVolumeView` cannot change volume in Simulator).
- Single-tap zones wait out double-tap zoom globally; recognized drags suppress taps.
- Recognized links never fire tap zones: resolve DOM link hits at touch-down (`WebPubTapGestureRecognizer`), never with timeouts or shared flags.
- Open page context menus suppress reader taps and page-turn pans until dismissal completes; `NativePageItem.makePreview()` returns `nil` when its `imageView` has no window (`UITargetedPreview` crashes on windowless views).
- Denied boundary turns answer with a directional nudge and `HapticFeedback.light()`; haptics fire only on discrete boundary crossings.
- Reader modal surfaces (book navigation sheet, EPUB image viewer, search/settings sheets) join the shared keyboard, volume-button, and tvOS remote input gating.
- tvOS reader chrome uses conditional insertion so the focus engine never reaches hidden chrome; the bottom control bar declares no container hit shape so empty areas fall through to reader tap zones.
- Paged DIVINA filmstrip (`PageFilmstripView`) appears only on paged iOS/macOS modes (never tvOS, Webtoon, or the mini bar), follows the committed page index, and bypasses implicit animation while dragging.
- The EPUB image viewer opens directly as a full-screen cover, closes on navigation, exports the untouched resource file via Share, and rejects `data:`/`blob:`/remote image sources.

### Manga Translation & Panel Mode (Reader)

- Manga translation is session-scoped opt-in on iOS/macOS (the session toggle never lives in Settings; Manga Tools holds model/provider/language config), defaults off per book, is mutually exclusive with Live Text, and is unsupported in Webtoon (Webtoon hides the toggle and command entries and cancels the session on switch).
- Every displayed page image hosts its own `MangaTranslationButton` in `NativePageItem` on iOS/macOS (appearing only once the image is displayed) and owns translation, retry, and original/translated switching for that page.
- Tapping an untranslated sibling page runs its own manual queue without dropping or force-retrying the focused page. The button is disabled when source and target primary languages match, and shows a failure icon only for real errors (empty recognition keeps the normal icon).
- The translation toggle is a capsule on the bottom bar's trailing edge plus the macOS Reader menu; settings open from the controls menu, with no long-press or shake gesture.
- Manga translation processes the committed view item first through one serial queue plus next-item prefetch; prefetch failures never notify and are never cached. Turning the feature off cancels the queue and clears overlays.
- Translation progress shows as phase icons on the focused page only, never an overlay or toast. Config, network, and provider errors notify even on automatic attempts; recognition/no-text errors notify only on manual retry.
- Translation caches key on displayed geometry and a synchronous language/provider/model stamp; UIKit/AppKit hosts re-render via `.mangaTranslation` invalidation, dismissing the translation settings sheet clears and re-runs the session table, and matching source/target primary languages skip inference.
- Panel Mode is iOS paged DIVINA (LTR/RTL) only, pins Cover and single-page layout, persists per book (`AppConfig.panelMode(for:)`), and carries across books within a session without saving for the next book.
- Panel-detection models have no selection state (per-role selection applies to `manga_ocr` only).
- Panel Mode entry is only the bottom-bar leading capsule (no long-press or menu entry); Double Tap and Long Press actions never trigger it, and zoom guards check `engaged`, never `isZoomed`. Button-driven exit awaits zoom-out completion before restoring the saved layout and transition.
- Panel Mode keeps walk state in `PanelModeController` without host callbacks, disables double-tap recognizers while engaged, and uses `PanelZoomController` (clearing its target also clears pending zoom).
- Panel detection runs on the original unrotated, unsplit page; page generations reject stale results, transient failures are never cached, and enabling Panel Mode never downloads a model implicitly (an uninstalled model opens the management view). The provider is replaced on active model version changes, keeping the old model usable until the replacement is prepared.
- The Manga Tools settings page sits directly below DIVINA Reader and owns translation config plus Panel Mode model management and zoom fill (also shown in compact in-reader Reader Settings when the direction supports Panel Mode). The catalog and packages carry the attribution required by each model's training data (Manga109-s for the panel detector, Manga109 for Koharu Layout HighRes).

## Sync, Offline & Caching

### Connection State & Instance Lifecycle

- `AppConfig.connectionState` (`online` / `offlineManual` / `offlineAuto` / `localOnly`) is the single source of truth for connectivity; write it only through `connectionState` and the `enter…`/`exitOfflineMode` helpers. `isOffline` and `offlineWasAutomatic` are read-only projections; only `.offlineAuto` permits automatic recovery.
- The local instance is identified by `LocalInstance.id` (`KomgaInstance.isLocal` / `Current.isLocal`), never by URL or a database column. `localOnly` is derived from `current.isLocal` and is never persisted as the stored Komga connection state.
- `APIClient` enforces a non-bypassable local-instance transport gate (`APIError.noServer`); `bypassOfflineCheck` never bypasses it. Explicit login/probe requests to a user-entered server URL remain allowed. `SSEService` and `BackgroundDownloadManager` also refuse local instances.
- Gate UI and services with semantic `InstanceCapabilities` rather than combining `isOffline` and `isLocal` at call sites: `canSync` (online Komga), `canModifyCatalog` (online Komga or Local Mode — read state, list membership, covers; Komga offline mode is read-only), `canEditLists` (list edit/reorder/delete: online admins and Local Mode), `canAdministerOnline` (online server admins), `canManageServer`, and `canManageLocalLibrary`. Because `connectionState` is not observable, SwiftUI views that react to connectivity changes keep `@AppStorage("isOffline")` as their invalidation subscription while reading `current.capabilities`. Hide connection-status, reconnect, and endpoint-switcher controls for local instances.
- `InstanceLifecycleCoordinator` is the single owner of instance activation, deactivation, and connectivity/scene-phase side effects; views and `AuthViewModel` delegate to it rather than assembling per-view startup sequences.
- `ProtectedAccessController` is the single owner of the protected-server access gate (`ProtectedAccessGate`): whether the current instance may render, device authentication, and the iOS leave behavior. `ContentView` only forwards instance-id and scene-phase changes and renders from it; never keep gate state in view `@State` or drive gate work from `.task(id:)`, which a mid-switch instance-id change would cancel. Gate work runs in tasks the controller owns, and the controller ignores instance changes while `.switching` (`AuthViewModel.switchTo` clears `current.instanceId` midway) and evaluates the switch target itself. The gate tracks instance identity, while protection is read from `Current.protected` so an edit to the active server takes effect immediately. It calls `InstanceLifecycleCoordinator.activate` once an instance unlocks; the coordinator runs the leave chain (`leaveProtectedServer`).
- `lockProtectedServersInBackground` (iOS): backgrounding revokes protected access and locks a protected server in place (the reader stays open); `.inactive` also masks the whole scene, including sheets, for the app switcher snapshot. On return the cover prompts once, then offers Unlock or switching to the local library; a cold launch goes straight to the local library instead of prompting. `leaveProtectedServerAutomatically` (nested under the lock toggle) replaces the prompt: on `.active` and on cold launch, never in `.background` where iOS can suspend a switch, the controller leaves at once behind the cover, which shows progress. The coordinator first tries the selected `protectedServerLeaveInstanceId`, re-fetched at switch time and required to still exist and be non-protected, with `InstanceSwitchPolicy.automatic`: a 3 s timeout, no retries, no alternate endpoints, and no alerts or toasts (`switchTo` and `enterLocalLibrary` default to `.interactive`, which is unchanged). A network failure lands in that server's auto-offline mode and recovers on its own; any other failure ends in the local library, and logout only happens if that fails too. Backgrounding during `.switching` leaves the controller's task running, and `.switching` is not locked again, so the next `.active` cannot start a second leave. Backgrounding invalidates pending device authentication as well as cached access. Only authentication feedback belongs on the cover, never the global toast stack. Logout and instance changes close the previous iOS reader session. The lock cover lives in its own key `UIWindow` above the reader, sheets and alerts; becoming key is what stops keyboard and volume-button page turns underneath, so reader hardware input must stay tied to its window being the scene's key window.
- Protected servers never reach external surfaces: widgets, Spotlight, reader and download Live Activities, Handoff, and Shortcuts actions. Async writers check `isServerProtected` for the instance they write; synchronous readers (reader Live Activity, Handoff) use `Current.protected`, which `ProtectedAccessController` re-syncs from the database on every activation and `ServerEditView` updates when protection of the current server changes. A change in protection refreshes or clears existing external content. Reader Handoff and Live Activities check the session’s instance against the signed-in instance, including when a macOS reader window outlives a server switch. All download activity paths use `liveActivityQueue`, including completion and failure. New external surfaces must apply the same gate.

### Server Instances, Endpoints & SSE

- A `KomgaInstance` represents one logical server + account and owns an ordered `[ServerEndpoint]` failover list; `Current.serverURL` / `komga_instances.server_url` hold the single active base URL. Legacy rows without endpoints synthesize one from `server_url`; `upsertInstance` matches by username plus normalized URL membership in `endpoints`.
- Endpoint health probes use a stateless ephemeral `GET /api/v2/users/me` decoding `User` (never trusting a bare HTTP 200), with in-memory-only results and throttled probes.
- Endpoint status renders as quiet inline text plus a small dot or spinner, never a tinted capsule fill, and never adds an extra line to the iPhone Settings server card.
- Switching endpoints within the active instance goes through `ServerEndpointSwitchService.switchEndpoint` (fresh host session, preserved instance state and SSE cursor, restoring the previous `Current` on failure), never `AuthViewModel.switchTo` or logout. Cross-instance switches belong to `AuthViewModel.switchTo`.
- Late responses from a previous base URL must not write session tokens, trigger re-login, increment offline failure tracking, or start failover (`APIClient.targetsCurrentServer`). Explicit login requests (`APIClient.performLogin`) never trigger the 401 session re-login: their credentials are the ones being checked, and `establishSession` has already pointed `current.serverURL` at the target while `current.authToken` may still belong to the outgoing server.
- Failover is sticky: probe alternate endpoints before entering auto-offline, and suppress offline tracking while an endpoint switch is in flight.
- SSE callbacks are single-assignment; implement dispatchers when multiple components consume the same event.
- Keep the SSE `Last-Event-ID` cursor in memory per instance/stream across suspension, recovery, and preference toggles, resetting it only on login/logout/account/server changes. Heartbeats and task snapshots never advance the cursor, delayed reconnects are single-assignment, and stale connection IDs cannot update state or reconnect.
- Parse SSE frames from raw bytes with `SSEEventParser` (never `AsyncBytes.lines`, which drops event-delimiting blank lines).

### Reading Progress

- Every reader applies `ReaderProgressRecordingGate` per book: unread or finished books withhold progress until the position moves at least `progressRecordingThreshold` pages from the settled session start, unless the book completes. Opening a book without turning a page never records progress, and once a book records in a session it keeps recording.
- EPUB restoration uses page-centre chapter fractions independently of whole-book page-start progress; older captures never replace newer device positions, and clearing an instance removes its device positions.
- `DatabaseOperator.saveLocalEpubProgression` atomically persists the device locator, browse progress, and pending intent according to `ProgressPersistenceMode` (`.localOnly` books never write `PendingProgress`).
- EPUB writes serialize through a session-owned task chain. `ReaderPresentationManager` awaits the persistence task returned by reader flush handlers before capturing checkpoints or releasing background time; remote-check resolution awaits the same chain before releasing held uploads.
- `ReaderProgressDispatchService` owns checkpoints/drains and delegates EPUB uploads to `ProgressSyncService` through one persistent queue; queue acknowledgments compare the sent snapshot before deleting, and automatic uploads suppress routine sync toasts.
- EPUB progression uploads snap the chapter fraction to the server's published WebPub positions via `EpubPageProgressionMapper` (Komga rejects fractions past a chapter's final position with 400) and encode `modified` with fractional seconds via `R2ProgressionCodec` (whole-second truncation turns rapid page turns into 409 conflicts). Local device positions keep the unsnapped page-centre fraction.
- Online progress pulls must first `await ProgressSyncService.syncPendingProgress` so they never overwrite newer queued local progress.

### EPUB Bookmark Sync

- On instances whose server profile advertises `epubBookmarks` (kmrs v0.27.6+), kmrs owns the EPUB bookmark list and `epub_bookmarks` is the local cache the reader renders; Komga, older kmrs, Local Mode, and incognito stay local-only.
- Bookmark writes persist the row and its `epub_bookmark_pending` outbox entry in one GRDB transaction. `EpubBookmarkSyncService` runs at most one coalesced loop per `(instanceId, bookId)`: it seeds pre-sync local rows once (`epub_bookmark_sync_state`, matched by UUID), drains the outbox oldest-first, and only replaces the cache from the server list when the book is seeded and the outbox is still empty in the replace transaction.
- Outbox acknowledgments (`clearPendingEpubBookmark(matching:)`) compare `operation` and `updatedAt` before deleting so an in-flight reply never clears a newer local mutation; failed or rejected replays skip the authoritative replace. Outgoing titles are capped by UTF-8 byte count to match kmrs validation.
- `EpubBookmarkAdded/Changed/Deleted` SSE events only invalidate the open book (debounced 400 ms, skipping events already reflected by the cached `modifiedAt`); cache replaces post `.epubBookmarksDidChange`. Reconnect and foreground transitions replay pending books, and `clearInstanceData` purges bookmarks, outbox, and seed flags.

### Downloads & Content Resolution

- `OfflineManager` remains a single `@globalActor` owning all download state in `OfflineManager.swift` (stored properties must stay on the actor declaration, never in extensions). Behavior is split by responsibility across `OfflineManager+Queue` (scheduling/debounce/suspension), `+ReadingPriority` (reader waiters and priority requests), `+Transfers` (in-process downloads and finalization), `+BackgroundTransfers` (iOS URLSession callbacks and Live Activity), `+Deletion` (cancellations and undo-staged removals), and `+Cleanup` (orphaned directories).
- `BookStorageLayout` is the sole owner of `OfflineBooks` paths, archive path normalization, WebPub resource mapping, backup exclusion, and legacy migration. Read-only lookups use non-creating `*URL` accessors; only write paths create directories.
- `BookContentStore` resolves readable content (`BookContentSource`), including PDF preparation stamps keyed by source size + mtime. Readers, thumbnails, and PDF preparation never gate file readability on `OfflineManager` download status (those checks only decide whether a download-to-read is needed).
- EPUB WebPub preparation coalesces concurrent requests per book (cancelling when the last waiter leaves), extracts off-actor into a per-session staging directory, sanitizes path components *before* rejecting `.`/`..` and verifies containment under the destination root, and atomically swaps into place.
- Only disposable server-downloaded artifacts (`BookContentSource.ownsSourceFile == true`) may be deleted after WebPub extraction or on corruption. User-owned `.localManaged` and `.localLinked` originals are never deleted by extraction, recovery, or orphan cleanup.
- Komga roles are independent (`ADMIN` does not imply `FILE_DOWNLOAD` or `PAGE_STREAMING`). `capabilities.canDownloadOffline` requires `FILE_DOWNLOAD`; `capabilities.canStreamPages` requires `PAGE_STREAMING` (gates page downloads, `ReaderPageLoadScheduler` network fetches, and `PanelPageImageLoader`); `capabilities.canReadOnline` is either role. Both `Book.downloadInfo` and `KomgaBook.downloadContentKind` resolve their `DownloadContentKind` through `DownloadContentKind.resolve`, and `capabilities.canDownload(_ kind:)` is the single permission check for downloading a book (`.pages` needs `canStreamPages`, all other kinds need `canDownloadOffline`). Local Mode requires neither. Single-book download UI checks `canDownload(kind)`; series/read-list/Dashboard download and offline-policy UI checks `canReadOnline`, and `DatabaseOperator+Offline`/`+Metadata` filter each queued book by `canDownload(kind)`. `retryFailedBooks` also filters per book by `canDownload(kind)`. `OfflineManager.startDownload` reports `.started` / `.skipped` / `.stop`: the queue advances past a blocked, synchronously completed (already on disk / zero pending pages), or synchronously failed book only after its terminal status write (or throwing 404 deletion) succeeds, and stops when that write fails. Queue processing only runs for the active instance; stale-instance triggers halt without mutating persisted statuses. Cancelling pending and removing downloaded or failed books stays available whenever `downloadStatus != .notDownloaded`. Switching instances suspends outgoing downloads as `.pending` (`APIError.noServer` is resumable).
- Cancelling a download removes its book directory; failed downloads keep partial content for resume. Queueing a download backfills a missing `KomgaSeries` row from the server.
- Readers wait via `OfflineManager.ensureReadableForReading` and `DownloadProgressTracker.progressStream(for:)` — never poll download status with `Task.sleep`.
- Terminal download transitions flow through `persistDownloadStatus`. Status/queue reads throw on database failure (never treat an unreadable database as empty), files are removed only after the status write lands, a failed final status write never advances the queue, and every exit path resumes or fails reading waiters.
- Series/read-list download rollups surface `failed` when nothing is in flight and any book failed; delta updates defer to a full recount whenever a failed state is involved. In-transaction rollups throw so SQL failures roll back rather than saving zeroed counts.
- Download-queue bookkeeping reads counts or the single next book, never the whole pending set.
- `OfflineManager.cleanupOrphanedFiles` skips in-flight downloads, aborts before deleting anything if download statuses are unreadable, skips unreadable book directories rather than treating them as empty, and never keeps a directory enumerator open between books.
- Clearing caches or server data goes through `CacheManager` and the GRDB stores only.
- `ThumbnailCache` is the multi-level cover cache (memory → disk → network) and seeds synchronously from memory so recreated cells never flash placeholders. Cover loads join one in-flight task per key, and a cancelled cell load still lands its result in the memory tier.
- Refresh covers via `ThumbnailCache.refreshThumbnail` (which posts `.thumbnailDidRefresh`); force refreshes drop in-flight registrations; file-level consumers use `ensureThumbnail`; page thumbnails stay out of the cover memory tier.
- User-initiated download deletions on every UI entry path are staged behind an undo toast (`PendingDownloadDeletion`); the commit deletes exactly the staged set, explicit re-download cancels staging, and background cleanup flows never stage.
- Cancel Download on a series, read list, collection, or batch selection cancels only pending/failed tasks (keeping completed downloads), flips affected protection sources to manual, and stages behind an undo toast; removing downloaded copies is a separate Remove action. Collections expose manual download actions (no persisted collection offline policy) computed from member-series rollups.

### Local Library (Server-less Mode)

- `LocalInstanceService` idempotently ensures the local instance, managed `local-default` library, and `local_sources` rows. Local libraries live in GRDB only; `LibraryManager` never fetches them over the network.
- Local imports are cataloged in GRDB with `downloadStatusRaw = "notDownloaded"`. `LocalLibraryImporter` serializes batches without dropping mid-import requests; duplicate imports are confirmed by full SHA-256 before being skipped; local read/unread and deletion go through `LocalBookOrganizer`.
- Managed originals live in `Documents/LocalLibrary/` and MUST remain included in device backups and visible in the Files app. Only disposable derived artifacts (WebPub trees, PDF derivatives, extracted pages) belong in `Application Support/OfflineBooks/<localInstanceId>/<bookId>/`.
- Delete from Device is managed-only and removes the original file before its GRDB rows inside the reconciler's exclusive queue; removing a linked library deletes only GRDB rows, derived artifacts, and caches.
- Linked-folder libraries (`LocalSourceKind.folder`) index user folders in place via security-scoped bookmarks retained only during active Local Mode sessions. Linked originals are never copied, modified, or deleted.
- Managed local imports become oneshots (`seriesId == bookId`) unless grouped by EPUB series metadata. Local cover rendering runs off-actor so it never blocks cache lookups; the coverless-EPUB negative cache is inode-keyed and never caches transient read or parse failures.
- Linked-folder root files are oneshots (unless grouped by EPUB series metadata), first-level subfolders are series, and deeper nesting is ignored. Linked locations use `<libraryId>/<pathInFolder>` keys (`LocalBookLocation`).
- Linked libraries expose `oneshotsDirectory` (`local_sources.oneshots_directory`, edited in `LocalLibraryEditSheet` from Settings → Libraries): matching Komga, any subfolder whose full path contains that string (case-insensitive; prefix `/` to anchor to the folder name's start) imports its books as oneshots instead of a series. When grouping rules change, unchanged files re-run the relocation pass so they switch between folder series and oneshots without losing progress.
- `LocalLibraryReconciler.shared` is the sole serial owner of managed commits, deletions, and scans. `reconcileOnForeground()` throttles automatic scans (failed scans clear the throttle); imports join an in-flight initial scan and reuse batch path reservations; each reconcile posts at most one coalesced change notification.
- Reconcile reads mappings before listing the directory and re-checks `fileExists` before pruning. Only staging files from other process tokens are swept, duplicate hashes are scoped per library, and series metric refreshes throw on SQL errors.
- Book identity follows content hash, not path: reconcile computes hashes before in-place refresh, tracks file inodes to detect same-size moves/swaps, and commits batch relocations atomically without unique-path collisions. Empty-series cleanup is deferred until batch moves and retained adoptions settle.
- In-place refresh clamps out-of-range 1-based `readProgress.page` and clears stale EPUB device positions when the manifest changes. iCloud-evicted placeholders are preserved per file.
- A missing `LocalLibrary/` directory counts as empty, but never prune when the root/bookmark or any subdirectory is unreadable or a file read/hash/mapping read fails; skip unparseable or DRM-protected files without blocking pruning. Local in-memory file caches include the inode in their keys.
- Local EPUBs are parsed locally (DRM fail-closed) and grouped by EPUB series metadata (`seriesGroupingTitle`, keyed by normalized `/series/<title>` inside the write transaction); ComicInfo `<Series>` is display-only.
- Local EPUB analysis mirrors Komga's server rules: image-only EPUBs (every spine page in the archive has at most 15 body-text characters and resolves to exactly one unique manifest image after per-page deduplication) are marked `epubDivinaCompatible` with `pages` populated so they open in DIVINA; series `readingDirection` aggregates the most frequent non-null `<spine page-progression-direction>` across member EPUBs, preserving locked directions and keeping existing ones when no EPUB declares a direction.
- Local reading state uses `.localOnly` persistence. Marking a local book or series unread clears `readProgress`, `PendingProgress`, EPUB device positions, and `epubProgressionRaw`.
- Local Mode supports Collections and Read Lists stored in GRDB (`DatabaseOperator+LocalLists`, routed through `CollectionService` / `ReadListService` when `current.isLocal`), including empty lists, drag reordering (`CollectionReorderSheet` / `ReadListReorderSheet`, shared with online Komga lists; saving an order marks the list ordered), and first-member covers via `LocalCoverLoader` (refreshed whenever local membership or order changes). Manual reordering is only offered when the list is **Ordered**; unordered collections and read lists expose `SeriesSortField` / `BookSortField` sorting on their detail pages (defaulting to title ascending and release date ascending to match Komga), querying `POST /api/v1/series/list` and `POST /api/v1/books/list` online because Komga's collection/readlist detail endpoints ignore `sort`. Komga offline mode keeps lists read-only; list edit/reorder/delete gates use `capabilities.canEditLists`, while Add to Collection / Read List uses `capabilities.canModifyCatalog`. Deleting local books, removing libraries, or sweeping empty series shells during relocation/regrouping prunes the vanished IDs from local collections and read lists in the same transaction.
- Local ComicInfo import maps `<SeriesGroup>` / `<Collections>` to series collections and `<AlternateSeries>` (+`<AlternateNumber>`), `<StoryArc>` (+`<StoryArcNumber>`), and `<ReadLists>` to ordered read lists (matching Komga's `ComicInfoProvider`), matching existing lists by case-insensitive name and creating missing ones on import and in-place file refresh. Per-library toggles live on `LocalSource` (`import_comicinfo_collections`, `import_comicinfo_readlists`, default on).
- External Open-In imports route through `LocalExternalImportCoordinator` and per-window `ExternalImportPromptHost` (importing directly in Local Mode, prompting first on Komga instances; claimed only by the active scene and presented above covers/sheets via `TopmostAlertPresenter` on iOS), releasing security scopes and temporary Inbox/tmp copies on every outcome.
- Only the primary scene handles external events, and `BrowseActionsMenu` hosts local Import / Add Folder / Rescan.

### Local Database & GRDB

- Shipped GRDB migrations in `LocalDatabase` are immutable: never edit a migration or helper that has shipped in a distributed `CURRENT_PROJECT_VERSION` (build number, e.g. TestFlight or App Store) or release tag — `MARKETING_VERSION` is not the lock boundary — and never rewrite frozen migrations solely to adopt newer conventions. Migrations created during an undistributed build cycle may be consolidated before that build ships; once its build number is distributed, every schema change is a new numbered migration.
- Migration bodies and schema helpers live only in `LocalDatabase.swift` (never in record models or feature stores) and use literal table/column names rather than model symbols.
- `SQLiteErrorLog.install()` is the first statement of `MainApp.init` (SQLite accepts the hook only before any connection opens).
- `LocalDatabaseBootstrap` is the single owner of opening, migrating, and wiring the local database (`DatabaseOperator`, `CustomFontStore`, `OfflineManager`, launch cleanup). Scenes gate on its `phase`, and non-UI entry points await `prepare()`; nothing else opens `LocalDatabase`. Local data reset is only reachable from a failed startup, never underneath an open connection.
- Shortcuts actions (`Features/Shortcuts`, iOS/macOS only) run without a scene: they await `LocalDatabaseBootstrap.prepare()`, act only on the current non-local, non-protected instance, and reuse feature services (e.g. `DashboardOfflineQueueService`) instead of duplicating view logic.
- Adding a persisted field requires updating the record's `CodingKeys` plus a migration with a safe default; verify both upgrade and fresh-install paths.
- Partial `BookMetadata` copies use `BookMetadata.updating(...)` instead of repeating full initializers.
- EPUB bookmarks are accessed only through `DatabaseOperator+EpubBookmarks`, storing a page-centre chapter fraction matched against the last accepted measured layout snapshot plus the server-owned `modifiedAt`; on `epubBookmarks` instances the table is the sync cache described under EPUB Bookmark Sync, otherwise purely local user state.
- Initial loading, pending-navigation, and error pages cannot toggle bookmarks; incognito sessions skip them (the bookmark sheet stays available when empty outside incognito); async loads validate book and instance; and `clearInstanceData` purges them.

### Manga Translation Persistence & Inference

- Manga translation caches and models are isolated per instance, model signature, and displayed geometry; cancelled attempts never publish or overwrite newer results. The downloaded-model registry is independent of the catalog; catalog entries with unknown engines are hidden from selection and fail before any download, so new engines can be published to the shared catalog without affecting older app versions.
- Manga models are downloaded explicitly (never bundled), verified, stored outside backups, and released from memory on reader close or memory warning. Model selection is per role, and `MangaModelSet.supports(_:for:)` tolerates unknown components.
- Provider configurations and API keys live in GRDB; custom provider requests enforce a 30-second timeout. Translation uses a configured custom provider, otherwise the on-device system provider on OS 26+, and reports missing configuration before OCR on older OS versions. Live Text and local LLMs are not used.
- Manga inference runs off-main; detectors use `.cpuAndGPU` except YOLO11n-seg, which runs `.cpuAndNeuralEngine` (GPU on Intel Macs, which lack an ANE) because its MPSGraph GPU specialization aborts the process, and any detector whose preferred load fails retries `.cpuOnly`. Recognizers (including Hayai's prefill/decode pair) run `.cpuOnly` to avoid ANE specialization memory growth, and vertical text is never de-rotated before recognition.
- Detector label entries may carry an optional per-class `threshold`; `rf_detr_seg` detectors take a LongestMaxSize top-left white letterbox input, read their input edge from the model description, rank all query/class pairs before applying per-class thresholds with one label per query, and serve `manga_ocr` only (Panel Mode still requires `body` boxes from `rf_detr`).
- Vertical overlay text applies only to Chinese/Japanese targets (`MangaTranslationLanguage.supportsVerticalLayout`; `textDirection` can override the gate).

### Read List Reading State

- Read-list reading state (`read_list_reading_states`) is user state kept apart from the `KomgaReadList` server mirror, synced via per-user Komga client settings (`kmreader.readlist.<lowercased id>`, Komga 1.20.0+).
- Reconcile uses last-write-wins (including stop tombstones) and applies remote state or pushes local changes only while the sync's instance is still current; the local snapshot loads independently of the network catch-up.
- Only ordered read lists participate, and a disabled setting performs no local reads/writes, no sync, and no client-settings requests. Ordered Local Mode read lists participate in local continuations without any client-settings requests (`AppConfig.isOffline` is also true in Local Mode).

### Server Profile & Reading Stats

- Server capabilities are read once per connection into `AppConfig.serverProfiles` (`/api/v1/server/info` + `/api/v1/settings`), never probed per feature; a failed refresh keeps the last profile.
- kmrs-only endpoints run only when the profile lists the feature — no 404 verdicts or recheck intervals, and an instance without a profile gets no kmrs features.
- `recentReadingDays` limits Keep Reading and On Deck on the server, in offline GRDB queries, and in the Keep Reading widget.
- Reading stats come from `/api/v1/stats/reading/*` when the profile lists `readingStats`, otherwise from local GRDB aggregation; cached snapshots record their `ReadingStatsDataSource`.

### Smart Lists & Reading Trackers

- Smart lists are kmrs-only, online-only DTOs (lists are not mirrored in GRDB; fetched member books/series are). Pins are client-local per instance; member queries reuse browse search filters without dropping lossy server predicates.
- Smart-list member lists revalidate on every book/series projection change and `.smartListMembershipDidChange` (triggered by remote read-progress SSE), never gated on `isSensitiveToReadingProgress`. Remote smart-list SSE events debounce through `ListProjectionSyncService` into `.smartListsDidChange`.
- Smart-list edit sheets send `search` only when the filter diverges from its baseline; visibility/sharing is admin-only, target is fixed after creation, sort is never stored (hiding preset saving), and smart lists have no download action.
- The Lists-page smart-list strip hides when unsupported, empty, or offline, and the library scope does not filter it.
- Reading trackers are kmrs per-user integrations (no native OAuth, never relay KMReader credentials to a provider); preferences clear on account switch, series actions are gated by per-user library preferences, management is online-only on iOS/macOS, and tvOS has no tracker UI.
- Trackers never submit empty remote fields, never call remote update on binding-only saves, never edit provider entries on unlink, and do not mirror server-side progress aggregation. Disconnect and unlink always require confirmation.
- Series detail exposes tracker binding chips plus a permanent Add Tracker button below the metadata chips (no section title or card); linked rows navigate to the series detail page.

## Browse & Dashboard

### Library Scope & Metrics

- Persist the pinned set (`dashboard.libraryIds`, empty = all) and root `LibraryBrowseScope` (`.pinned` / `.all` / `.library(id)` in `komga_instances.browse_scope_raw`) per instance. Launch and server switch restore it, falling back to `.pinned` (`.all` if no pins) when unset or invalid; same-instance re-activation keeps it, and logout unloads without writing storage. Loads check generation and instance.
- Root surfaces share `LibraryScopeSelectionStore` (which owns fallback when a scoped library vanishes); pushed pages keep page-local scope state and never rewrite the root scope. Widgets always follow the pinned set. iPad/macOS browse roots receive scope via `\.libraryScopeBinding` (a value-type binding, never closures in the environment), which pushed pages clear to `nil`.
- Library/server metrics are admin-only and come from kmrs `/api/v1/stats/*` when listed in the server profile, falling back to Komga actuator metrics for library size/series/books only on servers whose profile lacks stats; server metrics come only from `/api/v1/stats/server` with no fallback. Failed loads keep stored metrics.
- Never sum overlapping library roots client-side for all-libraries file size, never let the account page call admin-only session fallbacks, never let the UI revoke the current session, and never probe server shutdown via POST.

### Selection Mode & Batch Actions

- Full batch selection (`supportsSelectionMode`, disabled on tvOS) uses `SelectionActionsToolbar`; read-list/collection member removal uses `SelectionToolbar` and blocks deletion at full selection. Batch selection is available online and in Local Mode (where Edit Metadata and Delete Files stay hidden, leaving read state and Add to Collection / Read List); Delete Files is server-admin-only.
- The scroll-owning shell owns `BatchSelectionModel` and pins `BatchSelectionBar` to its bottom safe area via `.safeAreaInset(edge: .bottom)` (never inside scrolling content), hosting pickers/editors/alerts on the persistent shell through `.batchSelectionSheets(_:target:)`. Lists publish their selectable IDs to `selection.candidateIds`, bind row selection to `selection.selectedIds`, and reload on `selection.reloadID`. On iPhone series detail, active book selection hides the continue-reading `tabViewBottomAccessory` so bottom bars never stack.
- Select-all covers full GRDB membership on detail pages and only the loaded window on browse/dashboard pages; selections clear when the query or scope changes so batch actions never target hidden items.
- `BookBatchActions` / `SeriesBatchActions` own batch requests, re-sync, and notifications through sequential `BatchOperationController` runs (driven from `BatchSelectionModel+Books` / `+Series`); failed items stay selected for retry. Batch edits submit only dirty values and touched locks; file deletion goes through `BookDeletionService` / `SeriesDeletionService`. Batch offline actions (`BatchOfflineActionsMenuItems`, Komga instances only) queue downloads and set series offline policies online, while download removals and task cancellations stage behind undo toasts.
- Membership pickers take id arrays; a row is disabled only when already containing every selected id.

### Page Structure, Search & Pagination

- Browse and list surfaces split shell from content: the shell owns chrome, toolbar, and `.refreshable`; the content view owns the scrollable lists and receives real filter-sheet bindings (never `.constant`).
- Submitting a search queries Series, Books, Collections, and Read Lists by default (`SearchViewModel`), applying stored browse options and `searchIgnoreFilters` for series/books, with read lists loading via `syncAutomaticBooks: false` so search never stalls behind automatic-policy hydration.
- `SearchViewModel` guards re-appearing loads with `hasLoaded`/`loadedKey` (committed only when uncancelled) and discards stale responses by search/load ID. Child errors surface as one inline error with Retry.
- On iPad/macOS, the Dashboard search overlay appears only after a non-blank submit while the Dashboard stays mounted underneath; pushing a category uses the enclosing stack so popping restores the overlay. The search overview carries no `BrowseActionsMenu`, and `SearchCategoryDetailView` disables Filter while its query is empty.
- iOS search/dashboard strips use header links and iOS 18+ trailing overscroll via `\.pushNavDestination` (header link only on iOS 17) rather than a trailing View All card; macOS and tvOS keep `SearchViewAllCard` because they have no overscroll trigger. Collection and read-list search scope applies server-side only, and remote collection/read-list SSE events trigger a `ListProjectionSyncService` full sync.
- Paginate with `PaginationState(pageSize: 50)`: notification refreshes revalidate the loaded window via `replaceItems` (`reset()` only on initial load or explicit user action), and `.task` initial loads guard on a loaded-ID key so popping back from a child never resets pagination.
- Download Status browse filters (`BrowseDownloadFilter`, hidden in Local Mode and on the Offline tab) normalize to `.all` at the Series/Book view-model entry points in Local Mode (the shared `@AppStorage` browse options persist across instances). Offline/locally they query GRDB directly; online, `DownloadFilteredRemoteScanner` pages the server at a fixed page size (`remoteScanPage` cursor on the view model, advanced by both `load*` and `revalidateWindow`) and keeps IDs matching the local GRDB download status, revalidating the loaded window on `.downloadStatus` projection changes.
- Sort user-facing metadata lists with `Collection.localizedSorted()` (authors via `Author.sortedByRole()`); never revert to raw `.sorted()` (`MetadataIndex` keys and SQL ordering intentionally keep plain `.sorted()`). Online pinned items prepend client-side and are filtered out of the server stream.
- Empty and error states use `ContentUnavailableView` (via `BrowseStateView` for lists), never hand-drawn icon-and-text stacks.

### Metadata & Notable Entities

- Only Book and OneShot editors submit `notableEntities` (series `booksMetadata` is a read-only aggregate); `NotableEntitiesEditor` preserves unknown future kinds.
- `MetadataFilterConfig` stores notable-entity exact-pair filters; offline series residual filtering must run whenever a notable filter is active.

### Dashboard & Pull-to-Refresh

- Dashboard sections share `DashboardSectionLayout`, render nothing when empty, and never animate their first fill. The scope header always renders so sections never jump when libraries arrive, and its connection-status icon is the Dashboard's only connection-status indicator.
- Dashboard progress sections revalidate on `.readingProgress`; other sections revalidate only when `isSensitiveToReadingProgress`.
- Dashboard and Lists outer-page strips show the first page only, with deeper browsing on the section or single-type detail page.
- A `.refreshable` closure must await the reload it triggers, and the view carrying `.refreshable` must not read state mutated by that reload (keep view models on the shell, render state in child views). Fast-loading surfaces use `refreshableWithMinimumHold`.
- `DashboardRefreshCoordinator` handles only auto-refresh debounce and reader-session deferral; external reloads arrive as root-observed notifications. iOS/macOS Dashboards have no toolbar refresh button; tvOS keeps its header refresh button only when SSE is enabled and the instance is online.
- `LibraryScopeStore.load()` skips no-change assignments on every property so store reads never trigger spurious `@Observable` invalidations that cancel `.refreshable`.
- On iPhone, the Offline page pins its search bar (`navigationBarDrawer(displayMode: .always)`); library/account changes reload `OfflineView` children via `refreshTrigger` rather than replaying stale queries.
- `readListsInProgress` is an opt-in dashboard section driven by `ReadListReadingService.continuations`, continuing the in-progress book or the next unread after the last book read; On Deck and Keep Reading remain server-native sections. Library scope hides a continuation card without changing which book the list resolves to.
- `readListsInProgress` renders one card per list (most recent first, no pagination or detail page); while off, `isAvailable` hides it from Settings/Reset and ordered read-list pages show `ReadListContinuationHintView`.
- All section loads live in the central `DashboardViewModel` owned by `DashboardView` — never in section-view `.task`, lifecycle, or notification modifiers. Newer reloads supersede in-flight loads; never reintroduce load-once flags or `isLoading` guards that drop reloads.
- Section offline downloads live only on `DashboardSectionDetailView` (toolbar on iOS/macOS, inline on tvOS), offering latest 20 books for supporting sections and the whole section for Keep Reading / On Deck; never in the Dashboard home toolbar.

### Cards

- Card widths are fixed per platform/layout in `LayoutConfig` (no free-form density slider); grid cards share `GridCardView` and horizontal cards share `HorizontalCardSkeleton`, scaling text with `cardWidth`. Small cards are cover-only; book cards have no unread dot.
- `DashboardSection.cardKind` is only the default; user overrides live in `DashboardConfiguration.cardKindOverrides` (four kinds for books/read lists, three for series), survive section list edits in Settings, and stay in effect when the menu is hidden.
- Loading shimmer runs in Core Animation on the render server (static under Reduce Motion or after failure), and the thumbnail overlay/badge renders on the placeholder.
- Horizontal cards expose one tvOS focus target for cover + text (trailing accessories stay separate); badges never bounce `onAppear`.
- Tapping a book card opens the reader directly; book details live in the context menu.

## Detail Pages & Platform UI

### Detail Pages & komf

- Shared detail heroes and header zones follow the injected `detailHeroCentered` environment value (never read `horizontalSizeClass` inside shared hero subviews); content sections below the header always stay leading.
- Detail pages follow the fixed section hierarchy (hero → action card → timestamps → summary → chips → headline/membership sections) inside an eager `VStack` `ScrollView`, never a `LazyVStack`.
- Scope identity renders in `LibraryScopeHeader` on the Dashboard and as a caption after the content-type chip on browse pages and Offline.
- Series, ReadList, Collection, and Smart List details use the two-column `DetailWideLayoutView` (identity/about in the rail, lists in the right column) only when the detail column is at least `LayoutConfig.detailWideLayoutMinimumWidth` wide (on iOS requires iPad + regular size class); iPhone, tvOS, and narrow columns stay single-column.
- Book heroes navigate to the series through the series title link (no View Series button); state color appears only as text; headline titles are plain.
- All chip rows use `DetailChipFlow` (no per-field chip containers) and share one neutral fill constant; never use `scrollClipDisabled()` on wide-layout rails, and keep rail and main column as independent `ScrollView`s.
- komf is an admin-only kmrs integration gated by `KomfIntegrationStore.isAvailable` (a 409 re-reads the profile). Series and oneshot detail ellipsis menus carry a `Komf` submenu with Identify / Match / Reset Metadata (iOS/macOS), while `SeriesContextMenu` carries Identify / Match only.
- Track only komf jobs submitted by this instance, stop tracking on server switch, and run the standard post-edit refresh chain on completion.

### Tabs, Navigation & Scope Menus

- iPhone has four content tabs plus system Search (Dashboard, Library, Lists, Offline) — no Server tab — with Settings pushed from the iPhone-only Dashboard gear.
- iPadOS 18+ uses `PadTabView` (`sidebarAdaptable`, no search tab — search lives on the Dashboard via `.searchable` submitted at the same modifier level, and no `.id(nav)` root recreation); iPad users on iOS 18+ can opt into the classic split shell via `useClassicPadNavigation`.
- macOS and iOS 17 iPad use `MainSplitView` + `SidebarView`, iOS 17 iPhone uses `OldTabView`, and tvOS uses `TVTabView` (tvOS 18+) or `OldTabView` (tvOS 17), including Settings.
- Browsing a single library is navigation on every platform; the Pinned aggregate leads in the sidebar, tab section, and scope menu, and removing the last pin redirects it to All. iPhone pushed single-library pages carry no scope menu.
- In Local Mode, hide the Offline tab/link on every shell but keep the Server tab/link on iPad/macOS as the route back to Komga servers. Library admin actions live in Settings → Libraries, not on tab/sidebar rows.
- Split-view sidebars use a single Lists row, never per-item expandable sections.
- Series continue-reading on iPhone uses `tabViewBottomAccessory` on iOS 26.1+ (kept attached with `isEnabled` toggling visibility; never reintroduce a floating `safeAreaInset` bar), resolving the reading target from the local projection first.
- `NavDestination.browseLibrary` carries its `LibrarySelection` in the destination value (no side channels). Every tab/split shell attaches `deepLinkRouting(selection:path:home:downloads:search:searchDestination:)`, consuming `DeepLinkRouter.pendingDeepLink` on appear and on change; book/series links reset and push the home stack in one atomic assignment.
- Content-type switching always uses the `BrowseContentTypeMenu` chip (never a segmented picker) and offers series/books only.
- Scope menus are icon-only on iOS/macOS and always shown regardless of library count.
- Scope menu placement: iPhone trailing just left of the actions menu, iPad `.cancellationAction`, macOS `.navigation`. Glyphs are `line.3.horizontal` (all), `line.3.horizontal.decrease` (single library), and `checklist` (pinned subset); library rows carry no icons, and Pinned appears only while pins exist. The iPhone Search placeholder never shows a duplicate scope picker.

### Layout Toggle, Toolbars & Settings

- Browse layout switching lives in `LayoutModeMenu` at the leading edge of a full-width leading-aligned chip row (pages without a chip row place it above the content; the selection-mode button sits trailing). Never reintroduce toolbar layout pickers or `Spacer`-pushed trailing clusters.
- `BrowseActionsMenu` mirrors the chip row's layout, presets, and filters through the same per-type AppStorage keys.
- Navigation-bar titles are hidden on iOS/tvOS (`platformNavigationTitle` is macOS-only, never combined with `inlineNavigationTitle`); add no scroll-driven title visibility state. iPhone tab roots use `InlineLargeTitleToolbarItem`; pushed pages use `inlineNavigationTitle`.
- Share toolbar chrome through `InlineLargeTitleToolbarItem` and `LibraryScopeToolbarItem`.
- Keep at most one trailing toolbar button per content page (two when a primary action accompanies the ellipsis menu, plus the iPhone scope capsule); conditional trailing buttons sit inside unconditional ones. Route menu-triggered sheets through `deferMenuActionPresentation` and never put filter buttons into the system overflow menu; detail pages carry no Filter toolbar entries.
- Settings pages carry no group titles and follow the group order: Server (iPhone) / Display / Reading Stats / Reader (Reader Preferences, DIVINA Reader, Manga Tools, PDF, EPUB) / server management (iPhone, admin) / Behavior / Advanced / About.
- Libraries is admin-only on Komga instances (also visible in Local Mode). Settings stays reachable offline, Account is hidden in Local Mode, and System Features (Handoff/Spotlight) is linked on iOS and macOS, never tvOS.
- `ReaderPreferencesView` also holds session toggles (Keep Screen Awake, Reader Live Activity, Auto Full Screen), offline-reading toggles (Offline-first, Auto Delete Read), and the read-list continuation toggle.
- Reading Stats has its own Settings group above Reader (tvOS also keeps its dashboard header button). In-reader settings sheets stay compact with no description text.
- Manga Tools settings open with Text Direction and language pickers, show status via `ErrorManager` (no standalone status rows), keep provider rows selection-only (test/edit/delete in swipe/context menus, test results in a sheet-local alert), and expose destructive cache clearing as a toolbar action.
- Present the Settings connection control as a plain state-reflecting action (`ConnectionStatusButton` on the root iOS Settings toolbar — hidden for local instances — and the macOS Settings window toolbar), never a navigation row; the Server page keeps its own enter-offline/reconnect button, and a failed reconnect probe keeps the offline classification.
- Attach `.sheet`/`.onAppear` to the `Form`, never to a `Group` or `Section` inside it (SwiftUI duplicates the modifier onto every row); new settings pages register a `SettingsSection` case.

### Notifications

- Toasts share one bottom slot (`NotificationToastStack`): a newer toast supersedes the visible one (they never stack), a plain toast never supersedes an action toast (it queues until the action toast settles), and lifetime scales with content length.
- Reader toasts render in `ReaderNotificationOverlay` above full-screen reader content; never rely on the app-level `NotificationOverlay` inside the reader.
- Deferred destructive actions use `ErrorManager.notify(message:actionTitle:commit:cancel:)` / `notifyUndo`: update UI immediately, store the commit closure in `ErrorManager` (never in a view), fire the commit on timeout, replacement, or swipe-away, and run the cancel closure from the action button.
