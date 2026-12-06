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

- Persisted reading preferences belong in `ReaderSettingsSheet`; session-only options (such as page rotation) belong in the reader controls or platform command menu. Rotation is session-only and paged DIVINA only, never Webtoon.
- `ReaderViewModel` owns the committed semantic position (`ReaderViewItem` + focused `ReaderPageID`). `navigationTarget` is reserved for explicit navigation commands; rebuilds restore from the committed position, and a command resolving to the current position clears `navigationTarget` synchronously before committing.
- Seamless cross-book navigation treats the committed `ReaderPositionAnchor` as the source of truth: `.end` items retain their segment's final `ReaderPageID`, `currentBook` follows the segment, and `currentBookId` remains the whole-book load anchor.
- Split wide pages keep their committed side across rebuilds via `ReaderPositionAnchor.preferredSplitPart` / `ReaderViewItem.preferredSplitPart(preserving:)`.
- Whole-spread panning is opt-in only when Split Wide Pages is Scroll on iOS (`ReaderViewModel.keepsSplitSpreadsWhole`); every other mode and platform pages through split halves. Engines build `WholeSpreadPresentation` from their own mode, never the view model's dual flag.
- Whole-spread paged steps go through `ReaderViewModel.requestPagedStep(offset:)`: pan to the edge being exited first, land on the end edge when stepping back onto a spread, chain from an in-flight target, and turn directly while zoomed. Swipes pan freely; a page turn requires a new drag from the far edge, and tap zones wait for the page pan to fail.
- Both paged hosts share `PageScrollController` for spread placement, panning, and resting-edge reporting; hosts report a resting edge only while showing the committed page.

### Page Preparation & DIVINA Pipeline

- `ReaderPageLoadScheduler` decodes bitmaps via ImageIO under a short-edge pixel budget with zoom headroom. Originals on disk are never rewritten; Share exports original pixels (`ReaderViewModel.originalPageImage`), and animated posters decode at full size.
- Displayed-page preparation order is fixed: rotate, border-crop the whole page, then split halves. Never border-crop an individual split half.
- `ReaderContentService` performs DIVINA I/O and returns values without writing observable state; `ReaderViewItemGenerator` is a pure algorithm; `ReaderViewModel` owns all reader state and recaptures the committed anchor after segment preloads.
- DIVINA page load failures are typed `ReaderPageLoadFailure` values in `ReaderPageLoadScheduler` (cancellation is not failure), surfaced through page-presentation invalidation and retried only via `ReaderViewModel.retryImageLoad`.
- `ReaderViewModel.nextBookOfflineState` and `remainingUnreadCount(forSegmentBookId:)` update end-page/footer UI through the page-presentation invalidation channel; the status row keeps a constant-height alpha-toggled slot (collapsed in streaming mode).

### Curl, Cover & EPUB Engines

- Page Curl and Cover adapters never publish a position while mounting or dismantling, and cross update/rotation/teardown boundaries by stable item identity, never array indices or view tags.
- Programmatic turns keep their `setViewControllers` completion authoritative and never land while a pan is active. Cover/Fade adapters never finalize a turn across an item-list rebuild; idle neighbor slots stay composited underneath the front slot, and only the active front slot is interactive or exposed to accessibility.
- `epubRenderingEngine` defaults to `.webView`; macOS uses WebView only, and unsupported CoreText EPUB features surface an error rather than silently falling back.
- Both EPUB engines share `EpubReaderViewModel`'s committed chapter/page. Renderers report through `EpubPageViewController` and never write the view model or commit transitions directly; engine, theme, or viewport changes restore the saved position, and only the latest layout generation may commit.
- CoreText layout starts only after the chapter view is attached to a window with final safe-area geometry, and reapplies saved anchors across geometry changes until explicit user navigation.
- EPUB scrubbing emits haptics only at gesture activation and release (plus VoiceOver discrete adjustments), never on continuous preview changes.

### EPUB Navigation, Search & Pagination

- `EpubReaderViewModel` owns one immutable `EpubNavigationRequest`. Only measured content landings commit; loading states and provisional chapter-start callbacks never commit position, record progress, or lift upload suppression.
- Every adapter validates navigation identity before committing; layout generation independently invalidates geometry, CSS, and anchor work. Unresolved semantic destinations never animate a guessed page.
- Device positions (`epub_local_positions`) take precedence over the remote locator cache (`epubProgressionRaw`). Automatic remote restoration is allowed only on the first load without a saved position; later remote checks surface `EpubRemoteProgressBanner` (Jump / Continue Here) and hold uploads until resolved, without navigating on delayed responses.
- Chapter identity uses canonical `EpubResourceScheme` URLs, never raw file URLs or basename suffixes. All WebView and CoreText link taps funnel through `navigateToURL` and `positionBackStack`; footnote previews are native (`EpubFootnoteExtractor`), never page-JS.
- On iOS, EPUB chrome overlays a full-bleed pagination viewport and never resizes it on toggle. `EpubProgressScrubberView` shares one seek-target resolver for preview and landing, tracks drags 1:1 without implicit animation, and keeps the controls bar height constant.
- `EpubSearchModel` is session-scoped, publishes results at most 10 Hz with a final flush, performs literal case-folded/decomposed substring matching, and finishes missing text anchors at chapter start with a visible error.
- Paged and scrolled WebView pagination must wait for in-flight images (`fullExtentGuardScript`) before finalizing any extent-dependent destination (last page, fraction, fragment), and must ignore callbacks from superseded script invocations.

### Scroll, Error Surfaces & Input

- `ScrollReaderEngine` restores anchors strictly by page identity (`ReaderPositionAnchor`), never positional substitution.
- Book-level reader failures render `ReaderUnavailableView`. CoreText chapter-level failures render an in-chapter `CoreTextChapterErrorView` as a single placeholder page that emits no progress and re-lays out when revisited.
- Online next-book order follows the server's `/next` response (`skipReadOnNext` from the server profile); offline and local continue-reading apply the same rule via `Collection.nextToRead(after:isRead:)`.
- Read-list continuation is opt-in (`readListContinuationEnabled`); an explicit read-list context always wins and works regardless of the setting.
- Volume-button page turns are iOS-only and opt-in, active only while foregrounded with content ready and no sheet/context menu presented. Volume up steps forward in reading order (RTL-aware) through the reader's normal navigation path; verify on a physical device (`MPVolumeView` cannot change volume in Simulator).
- Single-tap zones wait out double-tap zoom globally; recognized drags suppress taps; recognized links never fire tap zones (resolve DOM link hits at touch-down, never with timeouts or shared flags). Open page context menus suppress reader taps and page-turn pans until dismissal completes.
- Denied boundary turns answer with a directional nudge and `HapticFeedback.light()`; haptics fire only on discrete boundary crossings.
- Manga translation is session-scoped opt-in on iOS/macOS, mutually exclusive with Live Text, and unsupported in Webtoon. It processes the committed view item first through one serial queue plus next-item prefetch, caches per displayed geometry and language/provider/model stamp, and skips inference when source and target primary languages match.
- Panel Mode is iOS paged DIVINA (LTR/RTL) only, pins Cover and single-page layout, and keeps walk state in `PanelModeController` without host callbacks. Detection runs on the original unrotated, unsplit page; transient failures are never cached, and enabling Panel Mode never downloads a model implicitly.

## Sync, Offline & Caching

### Connection State & Instance Lifecycle

- `AppConfig.connectionState` (`online` / `offlineManual` / `offlineAuto` / `localOnly`) is the single source of truth for connectivity; write it only through `connectionState` and the `enter…`/`exitOfflineMode` helpers. `isOffline` and `offlineWasAutomatic` are read-only projections; only `.offlineAuto` permits automatic recovery.
- The local instance is identified by `LocalInstance.id` (`KomgaInstance.isLocal` / `Current.isLocal`), never by URL or a database column. `localOnly` is derived from `current.isLocal` and is never persisted as the stored Komga connection state.
- `APIClient` enforces a non-bypassable local-instance transport gate (`APIError.noServer`); `bypassOfflineCheck` never bypasses it. Explicit login/probe requests to a user-entered server URL remain allowed. `SSEService` and `BackgroundDownloadManager` also refuse local instances.
- Gate server-management UI with `InstanceCapabilities` (`canManageServer`, `canManageLocalLibrary`). Because `connectionState` is not observable, SwiftUI online gates combine `current.capabilities.canManageServer && !isOffline` with `@AppStorage("isOffline")`. Hide connection-status, reconnect, and endpoint-switcher controls for local instances.
- `InstanceLifecycleCoordinator` is the single owner of instance activation, deactivation, and connectivity/scene-phase side effects; views and `AuthViewModel` delegate to it rather than assembling per-view startup sequences.

### Server Endpoints & SSE

- A `KomgaInstance` owns an ordered `[ServerEndpoint]` failover list, while `Current.serverURL` / `komga_instances.server_url` hold the single active base URL.
- Endpoint health probes use a stateless ephemeral `GET /api/v2/users/me` decoding `User` (never trusting a bare HTTP 200), with in-memory-only results and throttled probes.
- Switching endpoints within the active instance goes through `ServerEndpointSwitchService.switchEndpoint` (fresh host session, preserved instance state and SSE cursor), never `AuthViewModel.switchTo` or logout. Late responses from a previous base URL must not write session tokens, trigger re-login, or trip offline tracking (`APIClient.targetsCurrentServer`).
- Failover is sticky: probe alternate endpoints before entering auto-offline, and suppress offline tracking while an endpoint switch is in flight.
- SSE callbacks are single-assignment. Keep the `Last-Event-ID` cursor in memory per instance/stream, reset it on account/server changes, and parse frames from raw bytes with `SSEEventParser` (never `AsyncBytes.lines`). Stale connection IDs cannot update state or schedule reconnects.

### Reading Progress

- Every reader applies `ReaderProgressRecordingGate` per book: unread or finished books withhold progress until the position moves at least `progressRecordingThreshold` pages from the settled session start, unless the book completes. Opening a book without turning a page never records progress.
- EPUB restoration uses page-centre chapter fractions independently of whole-book page-start progress. `DatabaseOperator.saveLocalEpubProgression` atomically persists the device locator, browse progress, and pending intent according to `ProgressPersistenceMode` (`.localOnly` books never write `PendingProgress`).
- EPUB writes serialize through a session-owned task chain; flush handlers and remote-check resolution await that chain before releasing background time or uploading. Online progress pulls must first `await ProgressSyncService.syncPendingProgress` so they never overwrite newer queued local progress.

### Downloads & Content Resolution

- `BookStorageLayout` is the sole owner of `OfflineBooks` paths, archive path normalization, WebPub resource mapping, backup exclusion, and legacy migration. Read-only lookups use non-creating `*URL` accessors; only write paths create directories.
- `BookContentStore` resolves readable content (`BookContentSource`). Readers, thumbnails, and PDF preparation never gate file readability on `OfflineManager` download status (those checks only decide whether a download-to-read is needed).
- EPUB WebPub preparation coalesces concurrent requests per book (cancelling when the last waiter leaves), extracts off-actor into a per-session staging directory, verifies containment under the destination root, and atomically swaps into place.
- Only disposable server-downloaded artifacts (`BookContentSource.ownsSourceFile == true`) may be deleted after WebPub extraction or on corruption. User-owned `.localManaged` and `.localLinked` originals are never deleted by extraction, recovery, or orphan cleanup.
- Download and offline-policy UI is gated by `capabilities.canDownloadOffline`, backed by hard local-instance guards in `OfflineManager` and `DatabaseOperator`. Switching instances suspends outgoing downloads as `.pending` (`APIError.noServer` is resumable).
- Readers wait via `OfflineManager.ensureReadableForReading` and `DownloadProgressTracker.progressStream(for:)` — never poll download status with `Task.sleep`.
- Terminal download transitions flow through `persistDownloadStatus`. Status/queue reads throw on database failure (never treat an unreadable database as empty), files are removed only after the status write lands, and every exit path resumes or fails reading waiters.
- `ThumbnailCache` is the multi-level cover cache (memory → disk → network). Refresh covers via `ThumbnailCache.refreshThumbnail` (which posts `.thumbnailDidRefresh`); page thumbnails stay out of the cover memory tier.
- User-initiated download deletions are staged behind an undo toast (`PendingDownloadDeletion`); background cleanup flows never stage.

### Local Library (Server-less Mode)

- `LocalInstanceService` idempotently ensures the local instance, managed `local-default` library, and `local_sources` rows. Local libraries live in GRDB only; `LibraryManager` never fetches them over the network.
- Managed originals live in `Documents/LocalLibrary/` and MUST remain included in device backups and visible in the Files app. Only disposable derived artifacts (WebPub trees, PDF derivatives, extracted pages) belong in `Application Support/OfflineBooks/<localInstanceId>/<bookId>/`.
- Linked-folder libraries (`LocalSourceKind.folder`) index user folders in place via security-scoped bookmarks retained only during active Local Mode sessions. Linked originals are never copied, modified, or deleted.
- Linked-folder root files are oneshots (unless grouped by EPUB series metadata), first-level subfolders are series, and deeper nesting is ignored. Linked locations use `<libraryId>/<pathInFolder>` keys (`LocalBookLocation`).
- `LocalLibraryReconciler.shared` is the sole serial owner of managed commits, deletions, and scans. Foreground scans are throttled (`reconcileOnForeground()`); imports join an in-flight initial scan and reuse batch path reservations; each reconcile posts at most one coalesced change notification.
- Book identity follows content hash, not path: reconcile computes hashes before in-place refresh, tracks file inodes to detect same-size moves/swaps, and commits batch relocations atomically without unique-path collisions. Empty-series cleanup is deferred until batch moves and retained adoptions settle.
- Never prune a library when its root/bookmark or any subdirectory is unreadable or a file read/hash fails; skip unparseable or DRM-protected files without blocking pruning. Local in-memory file caches include the inode in their keys.
- Local EPUBs are parsed locally (DRM fail-closed) and grouped by EPUB series metadata (`seriesGroupingTitle`, keyed by normalized `/series/<title>` inside the write transaction); ComicInfo `<Series>` is display-only.
- Local reading state uses `.localOnly` persistence; marking a local book or series unread clears `readProgress`, `PendingProgress`, EPUB device positions, and `epubProgressionRaw`. Local instances do not expose Add to Collection or server offline policies.
- External Open-In imports route through `LocalExternalImportCoordinator` and per-window `ExternalImportPromptHost` (claimed only by the active scene, presented above covers/sheets via `TopmostAlertPresenter` on iOS), releasing security scopes and temporary Inbox/tmp copies on every outcome.

### Local Database & GRDB

- Shipped GRDB migrations in `LocalDatabase` are immutable: never edit a migration or helper that has shipped in a build or release tag. Migrations created during an unreleased development cycle (no distributed build number) may be consolidated before release; after release, every schema change is a new numbered migration.
- Migration bodies and schema helpers live only in `LocalDatabase.swift` and use literal table/column names rather than model symbols.
- `SQLiteErrorLog.install()` is the first statement of `MainApp.init` (SQLite accepts the hook only before any connection opens).
- Adding a persisted field requires updating the record's `CodingKeys` plus a migration with a safe default; verify both upgrade and fresh-install paths. Partial `BookMetadata` copies use `BookMetadata.updating(...)`.
- EPUB bookmarks are local user state accessed only through `DatabaseOperator+EpubBookmarks`, storing a page-centre chapter fraction matched against the last accepted measured layout snapshot; loading and error pages cannot toggle bookmarks, and incognito sessions skip them.
- Manga translation caches and models are isolated per instance, model signature, and displayed geometry; cancelled attempts never publish or overwrite newer results.
- Manga models are downloaded explicitly (never bundled), verified, stored outside backups, and released from memory on reader close or memory warning.
- Manga inference runs off-main; detectors use `.cpuAndGPU` while recognizers run `.cpuOnly` with fp32 mobile encoders to avoid ANE memory growth, and vertical text is never de-rotated before recognition.
- Read-list reading state (`read_list_reading_states`) syncs via per-user Komga client settings using last-write-wins reconcile (including stop tombstones); only ordered read lists participate, and a disabled setting performs no reads, writes, or requests.
- Server capabilities are read once per connection into `AppConfig.serverProfiles` (`/api/v1/server/info` + `/api/v1/settings`), never probed per feature; kmrs-only endpoints run only when the profile lists the feature.
- Smart lists are kmrs-only, online-only DTOs (lists are not mirrored in GRDB; fetched member books/series are). Pins are client-local per instance; member queries reuse browse search filters without dropping lossy server predicates.
- Reading trackers are kmrs per-user integrations (no native OAuth, never relay KMReader credentials to a provider). Never submit empty remote fields, never call remote update on binding-only saves, and never edit provider entries on unlink.

## Browse & Dashboard

### Library Scope & Metrics

- Keep the persisted per-instance pinned set (`dashboard.libraryIds`, empty = all) distinct from the session-only root `LibraryBrowseScope` (`.pinned` / `.all` / `.library(id)`). Root surfaces share `LibraryScopeSelectionStore`; pushed pages keep page-local scope state and never rewrite the root scope.
- Library/server metrics are admin-only and come from server stats endpoints (kmrs `/api/v1/stats/*` with documented fallbacks). Never sum overlapping library roots client-side for all-libraries file size, and never probe server shutdown via POST.

### Lists, Search & Pagination

- Full batch selection (`supportsSelectionMode`, disabled on tvOS) uses `SelectionActionsToolbar`; read-list/collection member removal uses `SelectionToolbar` and blocks deletion at full selection.
- Select-all covers full GRDB membership on detail pages and only the loaded window on browse/dashboard pages. Batch actions run sequentially through `BatchOperationController`.
- Buttons mixed with other content inside a `Form`/`List` row use `.buttonStyle(.borderless)` so the whole row does not trigger the action.
- Browse and list surfaces split shell from content: the shell owns chrome, toolbar, and `.refreshable`; the content view owns the scrollable lists and receives real filter-sheet bindings (never `.constant`).
- Submitting a search queries Series, Books, Collections, and Read Lists by default (`SearchViewModel`), guarding re-appearing loads with `hasLoaded` and discarding stale responses by search/load ID. iOS search/dashboard strips use header links and trailing overscroll rather than a trailing View All card.
- Paginate with `PaginationState(pageSize: 50)`: notification refreshes revalidate the loaded window via `replaceItems`, and `.task` initial loads guard on a loaded-ID key so popping back from a child never resets pagination.
- Sort user-facing metadata lists with `Collection.localizedSorted()` (authors via `Author.sortedByRole()`); online pinned items prepend client-side and are filtered out of the server stream.
- Empty and error states use `ContentUnavailableView` (via `BrowseStateView` for lists), never hand-drawn icon-and-text stacks.

### Dashboard & Pull-to-Refresh

- Dashboard sections share `DashboardSectionLayout`, render nothing when empty, and never animate their first fill. All section loads live in the central `DashboardViewModel` owned by `DashboardView` — never in section-view `.task` modifiers — and newer reloads supersede in-flight loads rather than being dropped.
- A `.refreshable` closure must await the reload it triggers, and the view carrying `.refreshable` must not read state mutated by that reload (keep view models on the shell, render state in child views). Fast-loading surfaces use `refreshableWithMinimumHold`.
- `readListsInProgress` is an opt-in dashboard section driven by `ReadListReadingService.continuations`; On Deck and Keep Reading remain server-native sections.
- Section offline downloads live only on `DashboardSectionDetailView`, never in the Dashboard home toolbar.
- Card widths are fixed per platform/layout in `LayoutConfig`; grid cards share `GridCardView` and horizontal cards share `HorizontalCardSkeleton`. Small cards are cover-only.
- Loading shimmer runs in Core Animation on the render server (static under Reduce Motion or after failure).
- Tapping a book card opens the reader directly; book details live in the context menu.

## Detail Pages & Platform UI

### Detail Pages & komf

- Shared detail heroes and header zones follow the injected `detailHeroCentered` environment value (never read `horizontalSizeClass` inside shared hero subviews). Detail pages compose the shared hero, `DetailActionCard`, `DetailChipFlow`, and section views inside an eager `VStack` `ScrollView`, never a `LazyVStack`.
- komf is an admin-only kmrs integration gated by `KomfIntegrationStore.isAvailable`; track only jobs submitted by this instance, stop tracking on server switch, and run the standard post-edit refresh chain on completion.

### Navigation, Toolbars & Settings

- iPhone has four content tabs plus system Search (Dashboard, Library, Lists, Offline) with Settings pushed from the Dashboard gear.
- iPadOS 18+ uses `PadTabView` (`sidebarAdaptable`, no search tab — search lives on the Dashboard via `.searchable` submitted at the same modifier level); macOS and classic iPad use `MainSplitView` + `SidebarView`; tvOS keeps its own tabs including Settings.
- In Local Mode, hide the Offline tab/link on every shell but keep the Server tab/link on iPad/macOS as the route back to Komga servers.
- Deep links route through `deepLinkRouting(selection:path:home:downloads:search:searchDestination:)`; book/series links reset and push the home stack in one atomic assignment.
- Share toolbar chrome through `InlineLargeTitleToolbarItem` and `LibraryScopeToolbarItem`.
- Keep at most one trailing toolbar button per content page (two when a primary action accompanies the ellipsis menu, plus the iPhone scope capsule); route menu-triggered sheets through `deferMenuActionPresentation` and never put filter buttons into the system overflow menu.
- Settings pages carry no group titles. Attach `.sheet`/`.onAppear` to the `Form`, never to a `Group` or `Section` inside it (SwiftUI duplicates the modifier onto every row).

### Notifications

- Toasts share one bottom slot (`NotificationToastStack`); a plain toast never supersedes an action toast (it queues until the action toast settles). Reader toasts render in `ReaderNotificationOverlay` above full-screen reader content.
- Deferred destructive actions use `ErrorManager.notify(message:actionTitle:commit:cancel:)` / `notifyUndo`: update UI immediately, store the commit closure in `ErrorManager` (never in a view), and run the cancel closure from the action button.
