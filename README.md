<div align="center">

# KMReader

<div>
  <img src="icon.svg" alt="KMReader Icon" width="128" height="128">
</div>

**Native SwiftUI Komga client for iOS, macOS, and tvOS — with a built-in server-less local library.**

[![iOS](https://img.shields.io/badge/iOS-17.5+-blue.svg)](https://www.apple.com/ios/)
[![macOS](https://img.shields.io/badge/macOS-14.4+-blue.svg)](https://www.apple.com/macos/)
[![tvOS](https://img.shields.io/badge/tvOS-17.0+-blue.svg)](https://www.apple.com/tv/)
[![Swift](https://img.shields.io/badge/Swift-6.0+-orange.svg)](https://swift.org/)
[![Xcode](https://img.shields.io/badge/Xcode-15.0+-blue.svg)](https://developer.apple.com/xcode/)

[![Download on the App Store](https://tools.applemediaservices.com/api/badges/download-on-the-app-store/black/en-us)](https://apps.apple.com/app/id6755198424)

</div>

## Important Features

### Readers

- DIVINA reader on iOS, macOS, and tvOS with LTR, RTL, vertical, Webtoon, spreads, zoom, page curl on iOS, cover, fade, and refresh transitions, tap zone layout presets, keyboard support, per-page rotation, border cropping, preload profiles, and per-book preferences.
- Panel Mode on iOS walks through paged LTR and RTL comics panel by panel using an explicitly downloadable detection model. Apple Pencil squeeze and double-tap gestures work on iPad, and optional volume-button page turns work across DIVINA, EPUB, and PDF on iOS.
- Manga translation: on-device text detection and OCR with downloadable model packs; translated text renders over the original bubbles, including vertical typesetting. Enable per reading session from the reader controls; custom AI providers or the system translation fallback.
- EPUB reader on iOS/macOS defaulting to the CoreText engine (with WebView available as a fallback), paged, scrolled, curl, or cover layouts, two-column spreads on wide screens, MathML and vector SVG rendering, dark-theme color adaptation, custom fonts with server font import, per-book themes and typography, full-text book search, cross-device bookmarks, footnote previews, long-press progress scrubbing, Look Up / Translate / Speak on selected text, and local-first position resume.
- PDF reader on iOS/macOS with native PDF or DIVINA mode, search, table of contents, page jump, automatic or explicit page presentation modes, spread layouts, configurable render quality, and continuous reading options.
- Animated GIF and WebP pages play inline. Peek mode (progress-free reading), page image actions, persistent reader progress overlays, AI upscaling, and iOS Live Text are supported where available.

### On My Device (Local Mode)

- Read without a Komga server: import CBZ, CBR, ZIP, RAR, PDF, and EPUB files from Files, the Share Sheet, or Open In on iOS and macOS.
- Link an existing folder as a library in place — originals are never copied, modified, or deleted — with Komga-style series grouping and a configurable Oneshots directory.
- Organize local books with collections and read lists, including ComicInfo list mappings, drag-to-reorder, and Start or Resume Reading on series.

### Browse and Discovery

- Dashboard sections for Keep Reading, On Deck, Recently Added, Recently Updated, and Read Lists in Progress, with per-section card styles, cover-tinted horizontal cards, and quick offline actions for current or full book sections where supported.
- A dedicated Lists page unifies collections and read lists on every platform, with pinned items first, sorting for unordered lists, and drag-to-reorder; on supported servers, smart lists evaluate saved searches live and can be created and edited in the app.
- Ordered read lists can continue like series: books navigate in list order from any entry point, and per-list reading state syncs across devices.
- Unified search across series, books, collections, and read lists with per-category result pages, plus metadata filters including age rating, release year, and notable entities such as characters, teams, and locations; all/any matching, saved filters, reading history, an adjustable pages-read heatmap, and optional unread-cover blur.
- Batch selection to mark read status, add items to lists, edit shared or per-book metadata, match series with komf on supported servers, or delete files as an admin.
- Reading stats aggregate on the server when available — with current and longest streaks — and fall back to on-device data otherwise.
- iPhone gets dedicated Library, Lists, and Search tabs for content-first browsing.
- Local database storage keeps large libraries, dashboards, logs, downloaded content, and offline browsing responsive.
- Server-specific dashboard library scopes, refreshed widget payloads, Spotlight indexing for downloaded content, plus iOS widgets and Home Screen quick actions for Keep Reading, Search, and Downloads.

### Offline and Sync

- Download books for offline reading across DIVINA, EPUB, and PDF workflows, filter series and books by download status, use bulk download actions, and optionally enable offline-first reading that prepares local content before opening the reader.
- Per-series and per-read-list policies support manual, unread-only, unread + cleanup, and all-books downloads.
- Downloaded library sections show book counts alongside storage usage, sync missing covers for offline data, and support pull to refresh on iOS and macOS.
- Large downloads stream to disk, while CBZ, CBR, PDF, and supported EPUB offline flows keep source files available and prepare pages on demand.
- Progress and offline changes sync when reconnecting, with stale progress protection and automatic recovery from server outages when offline mode was entered automatically. Cache controls cover pages and thumbnails.
- iOS background downloads and Live Activities show reader progress, incognito status, download progress, and processing state. A Download Latest Books Shortcuts action lets automations queue recent books without opening the app.

### Multi-Server and Management

- Save multiple Komga servers with multiple addresses per server, per-address custom HTTP headers for authenticating proxies, live reachability and latency checks, and automatic failover; each server remembers its last browsed library scope.
- Protect private servers with device authentication, optionally lock them when leaving the app and switch automatically to another server or On My Device on return.
- Sign in with username/password or API key — the login screen can create a key for you — set up a brand-new Komga server right from the login screen, and manage Komga API keys inside the app.
- On supported servers, manage AniList, MyAnimeList, Bangumi, and MangaBaka tracker accounts and series links, including provider search, remote reading status, progress edits, and linked-series browsing.
- Admin tools cover metadata editing, library management, media analysis, missing posters, duplicate files/pages, paginated log viewing and clearing, and complete filtered log export. Supported servers also expose update checks and user or administrator session management.
- A Server Info overview reports version, uptime, CPU, memory, disk, and content totals, with live task queue, sessions, and scheduled-task pages — on stock Komga servers too. On servers with the komf integration, Identify, Match, and Reset Metadata fetch metadata without leaving the app.

### Platform Highlights

- iOS/iPadOS: adaptable sidebar tabs on iPad, widgets, quick actions, Shortcuts actions, Spotlight search, Dynamic Island Live Activities, background downloads, Live Text, Apple Pencil gestures, and reader keyboard shortcuts.
- macOS: dedicated reader windows, menu bar reader actions, Spotlight search, keyboard shortcuts, and keyboard help.
- tvOS: remote-first DIVINA reading and TV-optimized browsing.

KMReader UI is localized in English, German, French, Japanese, Korean, Simplified Chinese, Traditional Chinese, Italian, Russian, and Spanish.

## User Guide

Learn how to use KMReader beyond the feature list:

- [Reading](https://kmworks.date/reader/reading/): choose and configure DIVINA, EPUB, and PDF readers.
- [On My Device](https://kmworks.date/reader/local/): read your own comics and ebooks without a server by importing files or linking a folder.
- [Offline reading and sync](https://kmworks.date/reader/offline/): download strategically, manage storage, and sync progress.
- [Browse and discover](https://kmworks.date/reader/library/): customize the dashboard, filters, lists, and Apple integrations.
- [Manga translation](https://kmworks.date/reader/translation/): set up on-device OCR and translation providers.
- [Settings by scenario](https://kmworks.date/reader/settings/): find which setting to use and what changes when you enable it.

## Getting Started

### Prerequisites

- Komga 1.20.0+ (optional — On My Device works without a server)
- Xcode 15.0+
- iOS 17.5+, macOS 14.4+, tvOS 17.0+

### Build and run

```bash
git clone https://github.com/kmworks/kmreader.git
cd kmreader
open KMReader.xcodeproj
```

```bash
make build-ios
make build-macos
make build-tvos

make run-ios-sim
make run-macos
make run-tvos-sim
```

## Compatibility

- Komga API v1 and v2

## Community

- [Discord](https://discord.gg/WQtE6VhjpP)

## Open Source Licenses

Third-party notices: [`OpenSourceLicenses.json`](KMReader/Resources/OpenSourceLicenses.json), also shown in the in-app licenses screen.
