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
- `navigationTarget` is reserved for explicit navigation commands; rebuilds restore from the committed position and adapter snapshots, never synthesize commands.
- A later interactive commit supersedes any restoration anchor; a command resolving to the current position clears `navigationTarget` synchronously before committing.
- Seamless cross-book navigation treats the committed `ReaderPositionAnchor` as the source of truth: `.end` items retain their segment's final `ReaderPageID`, `currentBook` follows the segment, and `currentBookId` remains the whole-book load anchor.
- Split wide pages keep their committed side across rebuilds via `ReaderPositionAnchor.preferredSplitPart` / `ReaderViewItem.preferredSplitPart(preserving:)`.
- Whole-spread panning is opt-in only when Split Wide Pages is Scroll on iOS (`ReaderViewModel.keepsSplitSpreadsWhole`); every other mode and platform pages through split halves. Engines build `WholeSpreadPresentation` from their own mode, never the view model's dual flag.
- Whole-spread paged steps go through `ReaderViewModel.requestPagedStep(offset:)`: pan to the edge being exited first, land on the end edge when stepping back onto a spread, chain from an in-flight target, and turn directly while zoomed.
- Whole-spread swipes pan freely; a page turn requires a new drag from the far edge, and tap zones wait for the page pan to fail.
- Both paged hosts share `PageScrollController` for spread placement, panning, and resting-edge reporting; hosts report a resting edge only while showing the committed page.

### Page Preparation & DIVINA Pipeline

- `ReaderPageLoadScheduler` decodes bitmaps via ImageIO under a short-edge pixel budget with zoom headroom.
- Originals on disk are never rewritten; Share exports original pixels (`ReaderViewModel.originalPageImage`), and animated posters decode at full size.
- Displayed-page preparation order is fixed: rotate, border-crop the whole page, then split halves. Never border-crop an individual split half.
- `ReaderContentService` performs DIVINA I/O and returns values without writing observable state; `ReaderViewItemGenerator` is a pure algorithm; `ReaderViewModel` owns all reader state and recaptures the committed anchor after segment preloads.
- DIVINA page load failures are typed `ReaderPageLoadFailure` values in `ReaderPageLoadScheduler` (cancellation is not failure), surfaced through page-presentation invalidation and retried only via `ReaderViewModel.retryImageLoad`.
- `ReaderViewModel.nextBookOfflineState` and `remainingUnreadCount(forSegmentBookId:)` update end-page/footer UI through the page-presentation invalidation channel.
- The end-page offline status row keeps a constant-height alpha-toggled slot (collapsed in streaming mode); the next-segment preload trigger distance must stay ahead of the download.
- The remaining-unread line renders only in a series context (never read-list context) and only while the count is positive.

### Curl, Cover & EPUB Engines

- Page Curl and Cover adapters never publish a position while mounting or dismantling, and cross update/rotation/teardown boundaries by stable item identity, never array indices or view tags.
- Programmatic turns keep their `setViewControllers` completion authoritative; `willTransitionTo` must not invalidate the in-flight transition token, and programmatic turns never land while a pan is active.
- Cover/Fade adapters never finalize a turn across an item-list rebuild; `teardown()` invalidates tokens, and a viewport size change cancels an in-flight drag.
- Idle Cover/Fade neighbor slots stay composited underneath the front slot (never `isHidden` or `alpha = 0` at rest); the coordinator alone owns slot `isHidden` and `alpha`, and only the active front slot is interactive or exposed to accessibility.
- EPUB paged modes run one live `EpubPageViewController` per chapter (bounded neighbor preloads), never one per page; curl and cover keep distinct mounting/transition coordinators.
- `epubRenderingEngine` defaults to `.webView`; macOS uses WebView only, and unsupported CoreText EPUB features surface an error rather than silently falling back.
- Both EPUB engines share `EpubReaderViewModel`'s committed chapter/page. Renderers report through `EpubPageViewController` and never write the view model or commit transitions directly.
- Engine, theme, or viewport changes restore the saved position, and only the latest layout generation may commit.
- `CoreTextEpubLayoutOperation` is created per reload and shared only within that reload's pipelines; no global layout session is shared.
- CoreText layout starts only after the chapter view is attached to a window with final safe-area geometry, and reapplies saved anchors across geometry changes until explicit user navigation.
- EPUB scrubbing emits haptics only at gesture activation and release (plus VoiceOver discrete adjustments), never on continuous preview changes.

### EPUB Navigation, Chrome & Pagination

- `EpubReaderViewModel` owns one immutable `EpubNavigationRequest`; cached/placeholder page counts never finish a request.
- Only measured content landings commit; loading states, provisional chapter-start callbacks, and error pages never commit position or record progress. Error pages finish the request without lifting remote-restoration suppression.
- Renderers own measurement, hosts own destination resolution, and Cover/Curl coordinators own mounting/transitions. Coordinators never clear semantic destination flags or acknowledge a command separately from its landing.
- Adapters retain one typed destination enum (never separate flags) and validate navigation identity plus layout generation before committing; unresolved semantic destinations never animate a guessed page.
- Device positions (`epub_local_positions`) take precedence over the remote locator cache (`epubProgressionRaw`); remote refresh and offline sync never write device positions.
- Automatic remote restoration is allowed only on the first load without a saved position. Later remote checks surface `EpubRemoteProgressBanner` (Jump / Continue Here), never auto-dismiss an unresolved choice, and hold uploads until resolved.
- Unmapped remote positions must never restore as page zero; held local positions persist with `needs_upload` and release later without changing their timestamp.
- Chapter identity uses canonical `EpubResourceScheme` URLs, never raw file URLs or basename suffixes.
- `positionBackStack` is the single back stack: seeks, TOC picks, bookmark picks, and link jumps push the committed origin; ordinary page turns and same-page releases never push, and popping never re-pushes.
- All WebView and CoreText link taps funnel through `navigateToURL`; footnote previews are native (`EpubFootnoteExtractor`), never page-JS.
- Theme changes restore publisher inline styles before applying overrides, and each injection replaces its own event listeners.
- Native ready handlers never synthesize positions; a provisional page count of one never rewrites a command to page zero; negative page indexes are never committed.
- Neighbor preloads never consume link commands for an inactive chapter; continuous WebView and native scrolled readers share one inverse page-offset mapping (`EpubScrollPagination`).
- On iOS, EPUB chrome overlays a full-bleed pagination viewport and never resizes it on toggle; while controls are visible, page taps only dismiss them, and drags/hardware turns auto-hide them.
- Never put `.iPadIgnoresSafeArea()` on `EpubReaderView.body`; freeze bar safe-area insets per container size so `.statusBarHidden` toggles never change bar height or re-paginate.
- Running header/footer labels live on the page surface; only the running header/footer is customizable (controls header/footer stay fixed).
- `EpubProgressScrubberView` shares one seek-target resolver for preview and landing and tracks drags 1:1 without implicit animation. `chapterPageCounts` keeps its measured-or-1 contract so navigation and neighbor preloading never consume estimates.
- Paged and scrolled WebView pagination must wait for in-flight images (`fullExtentGuardScript`) before finalizing any extent-dependent destination (last page, fraction, fragment), and must ignore callbacks from superseded script invocations.

### EPUB Search, Scroll & Error Surfaces

- `EpubSearchModel` is session-scoped, publishes results at most 10 Hz with a final flush, and performs literal case-folded/decomposed substring matching. Cancelled or superseded queries never append results; chapter read failures stay visible alongside partial results.
- Search picks and text anchors resolve against source geometry; missing text anchors finish at chapter start with a visible error.
- A committed search locator is reissued across relayouts without pushing another back-stack entry; new navigation or page movement releases it. The search sheet suspends keyboard and volume paging like other reader sheets.
- `ScrollReaderEngine` restores anchors strictly by page identity (`ReaderPositionAnchor`), never positional substitution.
- Book-level reader failures render `ReaderUnavailableView`. CoreText chapter-level failures render an in-chapter `CoreTextChapterErrorView` as a single placeholder page that emits no progress and re-lays out when revisited.
- CoreText text-selection dismissal never turns the page or opens a link; page turns, reloads, chapter errors, and window detach clear the selection, and image long-press takes precedence.

### Next Book, Read Lists & Reader Input

- Online next-book order follows the server's `/next` response with no client parameter or preference; the previous book always uses plain order, and Komga servers count `skipReadOnNext` as off.
- Offline and local continue-reading apply the server's `skipReadOnNext` rule via `Collection.nextToRead(after:isRead:)`; an appended next segment records the book it follows as its previous book.
- Read-list continuation is opt-in (`readListContinuationEnabled`); an explicit read-list context always wins, and non-incognito sessions record the entry point only while the setting is on.
- Volume-button page turns are iOS-only and opt-in, active only while foregrounded with content ready and no sheet/context menu presented. Volume up steps forward in reading order (RTL-aware) through the reader's normal navigation path; verify on a physical device (`MPVolumeView` cannot change volume in Simulator).
- Single-tap zones wait out double-tap zoom globally; recognized drags suppress taps.
- Recognized links never fire tap zones: resolve DOM link hits at touch-down (`WebPubTapGestureRecognizer`), never with timeouts or shared flags.
- Open page context menus suppress reader taps and page-turn pans until dismissal completes; `NativePageItem.makePreview()` returns `nil` when its `imageView` has no window (`UITargetedPreview` crashes on windowless views).
- Denied boundary turns answer with a directional nudge and `HapticFeedback.light()`; haptics fire only on discrete boundary crossings.
- Reader modal surfaces (book navigation sheet, EPUB image viewer, search/settings sheets) join the shared keyboard, volume-button, and tvOS remote input gating.
- tvOS reader chrome uses conditional insertion so the focus engine never reaches hidden chrome; the bottom control bar declares no container hit shape so empty areas fall through to reader tap zones.
- Paged DIVINA filmstrip (`PageFilmstripView`) appears only on paged iOS/macOS modes (never tvOS, Webtoon, or the mini bar), follows the committed page index, and bypasses implicit animation while dragging.
- The EPUB image viewer opens directly as a full-screen cover, closes on navigation, exports the untouched resource file via Share, and rejects `data:`/`blob:`/remote image sources.

### Manga Translation & Panel Mode (Reader)

- Manga translation is session-scoped opt-in on iOS/macOS (never in Settings, default off per book), mutually exclusive with Live Text, and unsupported in Webtoon (switching to Webtoon cancels the session).
- Manga translation processes the committed view item first through one serial queue plus next-item prefetch; prefetch failures never notify and are never cached.
- Translation caches key on displayed geometry and a synchronous language/provider/model stamp; UIKit/AppKit hosts re-render via `.mangaTranslation` invalidation, dismissing the translation settings sheet clears and re-runs the session table, and matching source/target primary languages skip inference.
- Panel Mode is iOS paged DIVINA (LTR/RTL) only, pins Cover and single-page layout, persists per book (`AppConfig.panelMode(for:)`), and carries across books within a session without saving for the next book.
- Panel Mode keeps walk state in `PanelModeController` without host callbacks, disables double-tap recognizers while engaged, and uses `PanelZoomController` (clearing its target also clears pending zoom).
- Panel detection runs on the original unrotated, unsplit page; page generations reject stale results, transient failures are never cached, and enabling Panel Mode never downloads a model implicitly. Model updates keep the previous model usable until the replacement is prepared.

## Sync, Offline & Caching

### Connection State & Instance Lifecycle

- `AppConfig.connectionState` (`online` / `offlineManual` / `offlineAuto` / `localOnly`) is the single source of truth for connectivity; write it only through `connectionState` and the `enter…`/`exitOfflineMode` helpers. `isOffline` and `offlineWasAutomatic` are read-only projections; only `.offlineAuto` permits automatic recovery.
- The local instance is identified by `LocalInstance.id` (`KomgaInstance.isLocal` / `Current.isLocal`), never by URL or a database column. `localOnly` is derived from `current.isLocal` and is never persisted as the stored Komga connection state.
- `APIClient` enforces a non-bypassable local-instance transport gate (`APIError.noServer`); `bypassOfflineCheck` never bypasses it. Explicit login/probe requests to a user-entered server URL remain allowed. `SSEService` and `BackgroundDownloadManager` also refuse local instances.
- Gate server-management UI with `InstanceCapabilities` (`canManageServer`, `canManageLocalLibrary`). Because `connectionState` is not observable, SwiftUI online gates combine `current.capabilities.canManageServer && !isOffline` with `@AppStorage("isOffline")`. Hide connection-status, reconnect, and endpoint-switcher controls for local instances.
- `InstanceLifecycleCoordinator` is the single owner of instance activation, deactivation, and connectivity/scene-phase side effects; views and `AuthViewModel` delegate to it rather than assembling per-view startup sequences.

### Server Instances, Endpoints & SSE

- A `KomgaInstance` represents one logical server + account and owns an ordered `[ServerEndpoint]` failover list; `Current.serverURL` / `komga_instances.server_url` hold the single active base URL. Legacy rows without endpoints synthesize one from `server_url`; `upsertInstance` matches by username plus normalized URL membership in `endpoints`.
- Endpoint health probes use a stateless ephemeral `GET /api/v2/users/me` decoding `User` (never trusting a bare HTTP 200), with in-memory-only results and throttled probes.
- Switching endpoints within the active instance goes through `ServerEndpointSwitchService.switchEndpoint` (fresh host session, preserved instance state and SSE cursor, restoring the previous `Current` on failure), never `AuthViewModel.switchTo` or logout. Cross-instance switches belong to `AuthViewModel.switchTo`.
- Late responses from a previous base URL must not write session tokens, trigger re-login, or trip offline tracking (`APIClient.targetsCurrentServer`).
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
- Online progress pulls must first `await ProgressSyncService.syncPendingProgress` so they never overwrite newer queued local progress.

### Downloads & Content Resolution

- `BookStorageLayout` is the sole owner of `OfflineBooks` paths, archive path normalization, WebPub resource mapping, backup exclusion, and legacy migration. Read-only lookups use non-creating `*URL` accessors; only write paths create directories.
- `BookContentStore` resolves readable content (`BookContentSource`), including PDF preparation stamps keyed by source size + mtime. Readers, thumbnails, and PDF preparation never gate file readability on `OfflineManager` download status (those checks only decide whether a download-to-read is needed).
- EPUB WebPub preparation coalesces concurrent requests per book (cancelling when the last waiter leaves), extracts off-actor into a per-session staging directory, verifies containment under the destination root, and atomically swaps into place.
- Only disposable server-downloaded artifacts (`BookContentSource.ownsSourceFile == true`) may be deleted after WebPub extraction or on corruption. User-owned `.localManaged` and `.localLinked` originals are never deleted by extraction, recovery, or orphan cleanup.
- Download and offline-policy UI is gated by `capabilities.canDownloadOffline`, backed by hard local-instance guards in `OfflineManager` and `DatabaseOperator`. Switching instances suspends outgoing downloads as `.pending` (`APIError.noServer` is resumable).
- Cancelling a download removes its book directory; failed downloads keep partial content for resume. Queueing a download backfills a missing `KomgaSeries` row from the server.
- Readers wait via `OfflineManager.ensureReadableForReading` and `DownloadProgressTracker.progressStream(for:)` — never poll download status with `Task.sleep`.
- Terminal download transitions flow through `persistDownloadStatus`. Status/queue reads throw on database failure (never treat an unreadable database as empty), files are removed only after the status write lands, a failed final status write never advances the queue, and every exit path resumes or fails reading waiters.
- Series/read-list download rollups surface `failed` when nothing is in flight and any book failed; delta updates defer to a full recount whenever a failed state is involved. In-transaction rollups throw so SQL failures roll back rather than saving zeroed counts.
- Download-queue bookkeeping reads counts or the single next book, never the whole pending set.
- `OfflineManager.cleanupOrphanedFiles` skips in-flight downloads, aborts before deleting anything if download statuses are unreadable, and skips unreadable book directories rather than treating them as empty.
- Clearing caches or server data goes through `CacheManager` and the GRDB stores only.
- `ThumbnailCache` is the multi-level cover cache (memory → disk → network). Refresh covers via `ThumbnailCache.refreshThumbnail` (which posts `.thumbnailDidRefresh`); force refreshes drop in-flight registrations; file-level consumers use `ensureThumbnail`; page thumbnails stay out of the cover memory tier.
- User-initiated download deletions on every UI entry path are staged behind an undo toast (`PendingDownloadDeletion`); the commit deletes exactly the staged set, explicit re-download cancels staging, and background cleanup flows never stage.

### Local Library (Server-less Mode)

- `LocalInstanceService` idempotently ensures the local instance, managed `local-default` library, and `local_sources` rows. Local libraries live in GRDB only; `LibraryManager` never fetches them over the network.
- Local imports are cataloged in GRDB with `downloadStatusRaw = "notDownloaded"`. `LocalLibraryImporter` serializes batches without dropping mid-import requests; local read/unread and deletion go through `LocalBookOrganizer`.
- Managed originals live in `Documents/LocalLibrary/` and MUST remain included in device backups and visible in the Files app. Only disposable derived artifacts (WebPub trees, PDF derivatives, extracted pages) belong in `Application Support/OfflineBooks/<localInstanceId>/<bookId>/`.
- Delete from Device is managed-only and removes the original file before its GRDB rows inside the reconciler's exclusive queue; removing a linked library deletes only GRDB rows, derived artifacts, and caches.
- Linked-folder libraries (`LocalSourceKind.folder`) index user folders in place via security-scoped bookmarks retained only during active Local Mode sessions. Linked originals are never copied, modified, or deleted.
- Linked-folder root files are oneshots (unless grouped by EPUB series metadata), first-level subfolders are series, and deeper nesting is ignored. Linked locations use `<libraryId>/<pathInFolder>` keys (`LocalBookLocation`).
- `LocalLibraryReconciler.shared` is the sole serial owner of managed commits, deletions, and scans. `reconcileOnForeground()` throttles automatic scans (failed scans clear the throttle); imports join an in-flight initial scan and reuse batch path reservations; each reconcile posts at most one coalesced change notification.
- Reconcile reads mappings before listing the directory and re-checks `fileExists` before pruning. Only staging files from other process tokens are swept, duplicate hashes are scoped per library, and series metric refreshes throw on SQL errors.
- Book identity follows content hash, not path: reconcile computes hashes before in-place refresh, tracks file inodes to detect same-size moves/swaps, and commits batch relocations atomically without unique-path collisions. Empty-series cleanup is deferred until batch moves and retained adoptions settle.
- In-place refresh clamps out-of-range 1-based `readProgress.page` and clears stale EPUB device positions when the manifest changes. iCloud-evicted placeholders are preserved per file.
- Never prune a library when its root/bookmark or any subdirectory is unreadable or a file read/hash fails; skip unparseable or DRM-protected files without blocking pruning. Local in-memory file caches include the inode in their keys.
- Local EPUBs are parsed locally (DRM fail-closed) and grouped by EPUB series metadata (`seriesGroupingTitle`, keyed by normalized `/series/<title>` inside the write transaction); ComicInfo `<Series>` is display-only.
- Local reading state uses `.localOnly` persistence. Marking a local book or series unread clears `readProgress`, `PendingProgress`, EPUB device positions, and `epubProgressionRaw`.
- Local instances do not expose Add to Collection or server offline policies.
- External Open-In imports route through `LocalExternalImportCoordinator` and per-window `ExternalImportPromptHost` (claimed only by the active scene, presented above covers/sheets via `TopmostAlertPresenter` on iOS), releasing security scopes and temporary Inbox/tmp copies on every outcome. Only the primary scene handles external events.

### Local Database & GRDB

- Shipped GRDB migrations in `LocalDatabase` are immutable: never edit a migration or helper that has shipped in a build or release tag, and never rewrite frozen migrations solely to adopt newer conventions. Migrations created during an unreleased development cycle (no distributed build number) may be consolidated before release; after release, every schema change is a new numbered migration.
- Migration bodies and schema helpers live only in `LocalDatabase.swift` (never in record models or feature stores) and use literal table/column names rather than model symbols.
- `SQLiteErrorLog.install()` is the first statement of `MainApp.init` (SQLite accepts the hook only before any connection opens).
- Adding a persisted field requires updating the record's `CodingKeys` plus a migration with a safe default; verify both upgrade and fresh-install paths.
- Partial `BookMetadata` copies use `BookMetadata.updating(...)` instead of repeating full initializers.
- EPUB bookmarks are local user state accessed only through `DatabaseOperator+EpubBookmarks`, storing a page-centre chapter fraction matched against the last accepted measured layout snapshot; loading and error pages cannot toggle bookmarks, incognito sessions skip them, async loads validate book and instance, and `clearInstanceData` purges them.

### Manga Translation Persistence & Inference

- Manga translation caches and models are isolated per instance, model signature, and displayed geometry; cancelled attempts never publish or overwrite newer results. The downloaded-model registry is independent of the catalog, and unknown engines fail before any download.
- Manga models are downloaded explicitly (never bundled), verified, stored outside backups, and released from memory on reader close or memory warning.
- Provider configurations and API keys live in GRDB; custom provider requests enforce a 30-second timeout. Live Text and local LLMs are not used.
- Manga inference runs off-main; detectors use `.cpuAndGPU` while recognizers run `.cpuOnly` with fp32 mobile encoders to avoid ANE memory growth, and vertical text is never de-rotated before recognition.

### Read List Reading State

- Read-list reading state (`read_list_reading_states`) is user state kept apart from the `KomgaReadList` server mirror, synced via per-user Komga client settings (`kmreader.readlist.<lowercased id>`, Komga 1.20.0+).
- Reconcile uses last-write-wins (including stop tombstones) and applies remote state or pushes local changes only while the sync's instance is still current; the local snapshot loads independently of the network catch-up.
- Only ordered read lists participate, and a disabled setting performs no local reads/writes, no sync, and no client-settings requests.

### Server Profile & Reading Stats

- Server capabilities are read once per connection into `AppConfig.serverProfiles` (`/api/v1/server/info` + `/api/v1/settings`), never probed per feature; a failed refresh keeps the last profile.
- kmrs-only endpoints run only when the profile lists the feature — no 404 verdicts or recheck intervals, and an instance without a profile gets no kmrs features.
- `recentReadingDays` limits Keep Reading and On Deck on the server, in offline GRDB queries, and in the Keep Reading widget.
- Reading stats come from `/api/v1/stats/reading/*` when the profile lists `readingStats`, otherwise from local GRDB aggregation; cached snapshots record their `ReadingStatsDataSource`.

### Smart Lists & Reading Trackers

- Smart lists are kmrs-only, online-only DTOs (lists are not mirrored in GRDB; fetched member books/series are). Pins are client-local per instance; member queries reuse browse search filters without dropping lossy server predicates.
- Smart-list member lists revalidate on every book/series projection change and `.smartListMembershipDidChange`, never gated on `isSensitiveToReadingProgress`. Edit sheets send `search` only when the filter diverges from its baseline; visibility/sharing is admin-only, and smart lists have no download action.
- Reading trackers are kmrs per-user integrations (no native OAuth, never relay KMReader credentials to a provider); preferences clear on account switch, and tvOS has no tracker UI.
- Trackers never submit empty remote fields, never call remote update on binding-only saves, never edit provider entries on unlink, and do not mirror server-side progress aggregation. Disconnect always requires confirmation.

## Browse & Dashboard

### Library Scope & Metrics

- Keep the persisted per-instance pinned set (`dashboard.libraryIds`, empty = all) distinct from the session-only root `LibraryBrowseScope` (`.pinned` / `.all` / `.library(id)`). The root scope resets on app start and server switch; selection loads validate generation and instance.
- Root surfaces share `LibraryScopeSelectionStore` (which owns fallback when a scoped library vanishes); pushed pages keep page-local scope state and never rewrite the root scope. Widgets always follow the pinned set. iPad/macOS browse roots receive scope via `\.libraryScopeBinding` (a value-type binding, never closures in the environment), which pushed pages clear to `nil`.
- Library/server metrics are admin-only and come from kmrs `/api/v1/stats/*`, falling back to Komga actuator metrics for library size/series/books only; server metrics come only from `/api/v1/stats/server` with no fallback.
- Never sum overlapping library roots client-side for all-libraries file size, never let the account page call admin-only session fallbacks, keep stored metrics on failed loads, and never probe server shutdown via POST.

### Selection Mode & Batch Actions

- Full batch selection (`supportsSelectionMode`, disabled on tvOS) uses `SelectionActionsToolbar`; read-list/collection member removal uses `SelectionToolbar` and blocks deletion at full selection. Delete Files is admin-only.
- Select-all covers full GRDB membership on detail pages and only the loaded window on browse/dashboard pages; selections clear when the query or scope changes so batch actions never target hidden items.
- `BookBatchActions` / `SeriesBatchActions` own batch requests, re-sync, and notifications through sequential `BatchOperationController` runs; views own only selection state, and failed items stay selected for retry. File deletion goes through `BookDeletionService` / `SeriesDeletionService`.
- Membership pickers take id arrays; a row is disabled only when already containing every selected id.

### Page Structure, Search & Pagination

- Browse and list surfaces split shell from content: the shell owns chrome, toolbar, and `.refreshable`; the content view owns the scrollable lists and receives real filter-sheet bindings (never `.constant`).
- Submitting a search queries Series, Books, Collections, and Read Lists by default (`SearchViewModel`), guarding re-appearing loads with `hasLoaded`/`loadedKey` (committed only when uncancelled) and discarding stale responses by search/load ID. Child errors surface as one inline error with Retry.
- iOS search/dashboard strips use header links and iOS 18+ trailing overscroll (header link only on iOS 17) rather than a trailing View All card. Collection and read-list search scope applies server-side only.
- Paginate with `PaginationState(pageSize: 50)`: notification refreshes revalidate the loaded window via `replaceItems` (`reset()` only on initial load or explicit user action), and `.task` initial loads guard on a loaded-ID key so popping back from a child never resets pagination.
- Sort user-facing metadata lists with `Collection.localizedSorted()` (authors via `Author.sortedByRole()`); never revert to raw `.sorted()` (`MetadataIndex` keys and SQL ordering intentionally keep plain `.sorted()`). Online pinned items prepend client-side and are filtered out of the server stream.
- Empty and error states use `ContentUnavailableView` (via `BrowseStateView` for lists), never hand-drawn icon-and-text stacks.

### Metadata & Notable Entities

- Only Book and OneShot editors submit `notableEntities` (series `booksMetadata` is a read-only aggregate); `NotableEntitiesEditor` preserves unknown future kinds.
- `MetadataFilterConfig` stores notable-entity exact-pair filters; offline series residual filtering must run whenever a notable filter is active.

### Dashboard & Pull-to-Refresh

- Dashboard sections share `DashboardSectionLayout`, render nothing when empty, and never animate their first fill. The scope header always renders so sections never jump when libraries arrive.
- All section loads live in the central `DashboardViewModel` owned by `DashboardView` — never in section-view `.task`, lifecycle, or notification modifiers. Newer reloads supersede in-flight loads; never reintroduce load-once flags or `isLoading` guards that drop reloads.
- Dashboard progress sections revalidate on `.readingProgress`; other sections revalidate only when `isSensitiveToReadingProgress`. Strips show the first page only, with deeper browsing on the section detail page.
- A `.refreshable` closure must await the reload it triggers, and the view carrying `.refreshable` must not read state mutated by that reload (keep view models on the shell, render state in child views). Fast-loading surfaces use `refreshableWithMinimumHold`.
- `DashboardRefreshCoordinator` handles only auto-refresh debounce and reader-session deferral; external reloads arrive as root-observed notifications. The Dashboard has no toolbar refresh button.
- On iPhone, the Offline page pins its search bar (`navigationBarDrawer(displayMode: .always)`); library/account changes reload `OfflineView` children via `refreshTrigger` rather than replaying stale queries.
- `readListsInProgress` is an opt-in dashboard section driven by `ReadListReadingService.continuations`; On Deck and Keep Reading remain server-native sections. Library scope hides a continuation card without changing which book the list resolves to.
- Section offline downloads live only on `DashboardSectionDetailView`, never in the Dashboard home toolbar.

### Cards

- Card widths are fixed per platform/layout in `LayoutConfig` (no free-form density slider); grid cards share `GridCardView` and horizontal cards share `HorizontalCardSkeleton`, scaling text with `cardWidth`. Small cards are cover-only; book cards have no unread dot.
- Card-kind overrides live on `DashboardSection.cardKind` and survive section list edits in Settings.
- Loading shimmer runs in Core Animation on the render server (static under Reduce Motion or after failure), and the thumbnail overlay/badge renders on the placeholder.
- Horizontal cards expose one tvOS focus target for cover + text (trailing accessories stay separate); badges never bounce `onAppear`.
- Tapping a book card opens the reader directly; book details live in the context menu.

## Detail Pages & Platform UI

### Detail Pages & komf

- Shared detail heroes and header zones follow the injected `detailHeroCentered` environment value (never read `horizontalSizeClass` inside shared hero subviews); content sections below the header always stay leading.
- Detail pages follow the fixed section hierarchy (hero → action card → timestamps → summary → chips → headline/membership sections) inside an eager `VStack` `ScrollView`, never a `LazyVStack`.
- Book heroes navigate to the series through the series title link (no View Series button); state color appears only as text; headline titles are plain.
- All chip rows use `DetailChipFlow` (no per-field chip containers) and share one neutral fill constant; never use `scrollClipDisabled()` on wide-layout rails, and keep rail and main column as independent `ScrollView`s.
- komf is an admin-only kmrs integration gated by `KomfIntegrationStore.isAvailable` (a 409 re-reads the profile); Reset Metadata lives on detail pages only. Track only jobs submitted by this instance, stop tracking on server switch, and run the standard post-edit refresh chain on completion.

### Tabs, Navigation & Scope Menus

- iPhone has four content tabs plus system Search (Dashboard, Library, Lists, Offline) — no Server tab — with Settings pushed from the iPhone-only Dashboard gear.
- iPadOS 18+ uses `PadTabView` (`sidebarAdaptable`, no search tab — search lives on the Dashboard via `.searchable` submitted at the same modifier level, and no `.id(nav)` root recreation); macOS and classic iPad use `MainSplitView` + `SidebarView`; tvOS keeps its own tabs including Settings.
- In Local Mode, hide the Offline tab/link on every shell but keep the Server tab/link on iPad/macOS as the route back to Komga servers. Library admin actions live in Settings → Libraries, not on tab/sidebar rows.
- Split-view sidebars use a single Lists row, never per-item expandable sections.
- Series continue-reading on iPhone uses `tabViewBottomAccessory` (never reintroduce a floating `safeAreaInset` bar), resolving the reading target from the local projection first.
- `NavDestination.browseLibrary` carries its `LibrarySelection` in the destination value (no side channels). Deep links route through `deepLinkRouting(selection:path:home:downloads:search:searchDestination:)`; book/series links reset and push the home stack in one atomic assignment.
- Scope menus offer series/books only via the `BrowseContentTypeMenu` chip (never a segmented picker), follow the platform placement/icon rules, and never appear alongside a duplicate scope picker on the iPhone Search placeholder.

### Layout Toggle, Toolbars & Settings

- Browse layout switching lives in `LayoutModeMenu` at the leading edge of a full-width leading-aligned chip row (never reintroduce toolbar layout pickers or `Spacer`-pushed trailing clusters).
- Navigation-bar titles are hidden on iOS/tvOS (`platformNavigationTitle` is macOS-only, never combined with `inlineNavigationTitle`); add no scroll-driven title visibility state. iPhone tab roots use `InlineLargeTitleToolbarItem`; pushed pages use `inlineNavigationTitle`.
- Share toolbar chrome through `InlineLargeTitleToolbarItem` and `LibraryScopeToolbarItem`.
- Keep at most one trailing toolbar button per content page (two when a primary action accompanies the ellipsis menu, plus the iPhone scope capsule); conditional trailing buttons sit inside unconditional ones. Route menu-triggered sheets through `deferMenuActionPresentation` and never put filter buttons into the system overflow menu; detail pages carry no Filter toolbar entries.
- Settings pages carry no group titles, keep the established group order, restrict Libraries to admins, and present the connection control as a plain action (`ConnectionStatusButton`), never a navigation row.
- Manga settings surface status via `ErrorManager` and show provider test results in a sheet-local alert.
- Attach `.sheet`/`.onAppear` to the `Form`, never to a `Group` or `Section` inside it (SwiftUI duplicates the modifier onto every row); new settings pages register a `SettingsSection` case.

### Notifications

- Toasts share one bottom slot (`NotificationToastStack`): a newer toast supersedes the visible one (they never stack), and a plain toast never supersedes an action toast (it queues until the action toast settles).
- Reader toasts render in `ReaderNotificationOverlay` above full-screen reader content; never rely on the app-level `NotificationOverlay` inside the reader.
- Deferred destructive actions use `ErrorManager.notify(message:actionTitle:commit:cancel:)` / `notifyUndo`: update UI immediately, store the commit closure in `ErrorManager` (never in a view), and run the cancel closure from the action button.
