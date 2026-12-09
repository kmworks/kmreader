//
// EpubBookmarkSyncService.swift
//
//

import Foundation

/// Pure server ↔ local bookmark rules, kept apart from the network so the
/// merge decisions stay reviewable on their own.
nonisolated enum EpubBookmarkMapping {
  /// Server row → cache row. Unreadable ids are dropped: kmrs only accepts
  /// UUIDs, so anything else cannot be addressed by a later PUT or DELETE.
  static func bookmark(
    from dto: EpubBookmarkDto,
    instanceId: String,
    bookId: String
  ) -> EpubBookmark? {
    guard let id = UUID(uuidString: dto.id) else { return nil }
    let createdAt = date(dto.createdAt, fallback: Date())
    return EpubBookmark(
      id: id,
      instanceId: instanceId,
      bookId: bookId,
      chapterIndex: max(dto.chapterIndex, 0),
      chapterHref: dto.chapterHref,
      chapterFraction: clamp(dto.chapterFraction),
      totalProgression: clamp(dto.totalProgression),
      chapterTitle: title(dto.chapterTitle),
      createdAt: createdAt,
      modifiedAt: date(dto.modifiedAt ?? "", fallback: createdAt)
    )
  }

  /// Null when the row cannot be uploaded yet: the server rejects a blank href.
  static func locationBody(from bookmark: EpubBookmark) -> EpubBookmarkLocationBody? {
    let href = bookmark.chapterHref.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !href.isEmpty else { return nil }
    return EpubBookmarkLocationBody(
      chapterIndex: max(bookmark.chapterIndex, 0),
      chapterHref: href,
      chapterFraction: clamp(bookmark.chapterFraction),
      totalProgression: clamp(bookmark.totalProgression),
      chapterTitle: title(bookmark.chapterTitle),
      createdAt: rfc3339(bookmark.createdAt)
    )
  }

  /// Local rows the server does not have yet: the first sync uploads these
  /// instead of letting the authoritative list delete bookmarks the user saved
  /// before the server owned them.
  static func localMissingFromRemote(
    local: [EpubBookmark],
    remote: [EpubBookmarkDto],
    instanceId: String,
    bookId: String
  ) -> [EpubBookmark] {
    let remoteRows = remote.compactMap {
      bookmark(from: $0, instanceId: instanceId, bookId: bookId)
    }
    return local.filter { candidate in
      guard !candidate.chapterHref.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
      else { return false }
      return !remoteRows.contains { sameLocation($0, candidate) }
    }
  }

  /// Matches the reader's own "bookmark on this page" tolerance: the same id, or
  /// the same chapter within 1% of it — the same rule that stops a toggle from
  /// stacking a second bookmark on the page it just marked.
  static func sameLocation(_ lhs: EpubBookmark, _ rhs: EpubBookmark) -> Bool {
    if lhs.id == rhs.id { return true }
    guard normalizedHref(lhs.chapterHref) == normalizedHref(rhs.chapterHref) else {
      return false
    }
    return abs(lhs.chapterFraction - rhs.chapterFraction) <= 0.01
  }

  /// kmrs formats timestamps with the `time` crate's RFC 3339 writer, which
  /// includes fractional seconds only when they are non-zero.
  static func date(_ value: String, fallback: Date) -> Date {
    guard !value.isEmpty else { return fallback }
    let formatter = ISO8601DateFormatter()
    formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
    if let parsed = formatter.date(from: value) { return parsed }
    formatter.formatOptions = [.withInternetDateTime]
    return formatter.date(from: value) ?? fallback
  }

  static func rfc3339(_ date: Date) -> String {
    let formatter = ISO8601DateFormatter()
    formatter.formatOptions = [.withInternetDateTime]
    return formatter.string(from: date)
  }

  private static func clamp(_ value: Double) -> Double {
    guard value.isFinite else { return 0 }
    return min(max(value, 0), 1)
  }

  /// The server rejects titles over 4 KiB, and an over-long title cannot be
  /// fixed on replay, so it is trimmed before the request leaves the device.
  private static func title(_ value: String?) -> String? {
    guard let value, !value.isEmpty else { return nil }
    return String(value.prefix(4096))
  }

  /// Mirrors the reader's chapter matching so seeding compares the same hrefs
  /// the UI resolves a bookmark through.
  static func normalizedHref(_ href: String) -> String {
    var trimmed = href.trimmingCharacters(in: .whitespacesAndNewlines)

    if let range = trimmed.range(of: "/resource/", options: .backwards) {
      trimmed = String(trimmed[range.upperBound...])
    }

    if let components = URLComponents(string: trimmed), !components.path.isEmpty {
      return components.path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
    }
    return trimmed.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
  }
}

/// Reconciles the local EPUB bookmark cache with kmrs.
///
/// The server is the authority, but the local rows stay what the reader shows,
/// so a write is applied locally and queued: the queue is replayed before the
/// list fetch, and the cache is only replaced while the queue is empty. A
/// bookmark deleted on another device therefore disappears without a tombstone,
/// and a write made during a reconcile is never overwritten by a stale list.
actor EpubBookmarkSyncService {
  static let shared = EpubBookmarkSyncService()

  private let logger = AppLogger(.sync)
  private var isReconciling = false
  private var idleWaiters: [CheckedContinuation<Void, Never>] = []

  private init() {}

  /// One reconcile per book at a time; a caller that arrives mid-sync waits and
  /// then runs again, because the finished sync may have changed the cache.
  func reconcile(instanceId: String, bookId: String) async {
    guard supportsRemote(instanceId: instanceId) else { return }

    while isReconciling {
      await withCheckedContinuation { continuation in
        if isReconciling {
          idleWaiters.append(continuation)
        } else {
          continuation.resume()
        }
      }
      guard supportsRemote(instanceId: instanceId) else { return }
    }

    isReconciling = true
    defer {
      isReconciling = false
      let waiters = idleWaiters
      idleWaiters.removeAll()
      for waiter in waiters {
        waiter.resume()
      }
    }

    await reconcileBook(instanceId: instanceId, bookId: bookId)
  }

  /// Flushes every queued bookmark write for the instance. Called when the app
  /// comes back online or returns to the foreground, so bookmarks saved while
  /// offline reach the server without opening the book again.
  func replayAllPending(instanceId: String) async {
    guard supportsRemote(instanceId: instanceId),
      let database = await DatabaseOperator.databaseIfConfigured(),
      let bookIds = try? await database.pendingEpubBookmarkBookIds(instanceId: instanceId),
      !bookIds.isEmpty
    else { return }

    logger.info("🔄 Replaying queued EPUB bookmarks for \(bookIds.count) book(s)")
    for bookId in bookIds {
      guard supportsRemote(instanceId: instanceId) else { return }
      await reconcile(instanceId: instanceId, bookId: bookId)
    }
  }

  // MARK: - Book reconcile

  private func reconcileBook(instanceId: String, bookId: String) async {
    guard
      supportsRemote(instanceId: instanceId),
      let database = await DatabaseOperator.databaseIfConfigured()
    else { return }

    await seedIfNeeded(database: database, instanceId: instanceId, bookId: bookId)
    await replayPending(database: database, instanceId: instanceId, bookId: bookId)

    guard supportsRemote(instanceId: instanceId) else { return }

    let remote: [EpubBookmarkDto]
    do {
      remote = try await EpubBookmarkService.fetchBookmarks(bookId: bookId)
    } catch {
      // Keeping the cache untouched is the whole point: a failed fetch must not
      // look like "the server has no bookmarks".
      logger.warning(
        "⚠️ EPUB bookmark list failed for book \(bookId): \(error.localizedDescription)")
      return
    }
    guard supportsRemote(instanceId: instanceId) else { return }

    let bookmarks = remote.compactMap {
      EpubBookmarkMapping.bookmark(from: $0, instanceId: instanceId, bookId: bookId)
    }
    do {
      let replaced = try await database.replaceEpubBookmarksIfIdle(
        instanceId: instanceId,
        bookId: bookId,
        bookmarks: bookmarks
      )
      if !replaced {
        logger.debug(
          "Deferred EPUB bookmark replace for book \(bookId): queued writes remain")
      }
    } catch {
      logger.error("Failed to replace EPUB bookmarks for book \(bookId): \(error)")
    }
  }

  /// The first successful reconcile uploads the local-only rows instead of
  /// letting the authoritative replace delete them, then records the book as
  /// offered so a deliberately emptied server list is never re-seeded.
  private func seedIfNeeded(
    database: DatabaseOperator,
    instanceId: String,
    bookId: String
  ) async {
    guard let seeded = try? await database.epubBookmarksAreSeeded(
      instanceId: instanceId, bookId: bookId), seeded == false
    else { return }
    guard let local = try? await database.fetchEpubBookmarks(
      instanceId: instanceId, bookId: bookId)
    else { return }

    let remote: [EpubBookmarkDto]
    do {
      remote = try await EpubBookmarkService.fetchBookmarks(bookId: bookId)
    } catch {
      // Leave the book unseeded: the next reconcile retries the comparison
      // rather than deciding from a list that never arrived.
      return
    }

    let uploads = EpubBookmarkMapping.localMissingFromRemote(
      local: local,
      remote: remote,
      instanceId: instanceId,
      bookId: bookId
    )
    do {
      try await database.seedEpubBookmarks(
        instanceId: instanceId, bookId: bookId, uploads: uploads)
      if !uploads.isEmpty {
        logger.info("Seeded \(uploads.count) local EPUB bookmark(s) for book \(bookId)")
      }
    } catch {
      logger.error("Failed to seed EPUB bookmarks for book \(bookId): \(error)")
    }
  }

  private func replayPending(
    database: DatabaseOperator,
    instanceId: String,
    bookId: String
  ) async {
    guard
      let pending = try? await database.pendingEpubBookmarks(
        instanceId: instanceId, bookId: bookId)
    else { return }

    for item in pending {
      guard supportsRemote(instanceId: instanceId) else { return }
      do {
        try await replay(item, database: database, instanceId: instanceId, bookId: bookId)
        try await database.clearPendingEpubBookmark(
          instanceId: instanceId, bookId: bookId, bookmarkId: item.bookmarkId)
      } catch {
        if EpubBookmarkService.isPermanentRejection(error) {
          // The request can never succeed (bad shape, no permission): drop it so
          // the rest of the queue is not blocked behind a dead entry.
          logger.info(
            "⏭️ Dropped rejected EPUB bookmark \(item.operation.rawValue) for \(item.bookmarkId)"
          )
          try? await database.clearPendingEpubBookmark(
            instanceId: instanceId, bookId: bookId, bookmarkId: item.bookmarkId)
          continue
        }
        logger.warning(
          "⚠️ Keeping queued EPUB bookmark \(item.operation.rawValue) \(item.bookmarkId): \(error)"
        )
        return
      }
    }
  }

  private func replay(
    _ item: PendingEpubBookmark,
    database: DatabaseOperator,
    instanceId: String,
    bookId: String
  ) async throws {
    switch item.operation {
    case .delete:
      try await EpubBookmarkService.deleteBookmark(
        bookId: bookId, bookmarkId: item.bookmarkId)

    case .upsert:
      // The row itself is the payload. A missing row means the bookmark was
      // removed after the upsert was queued, so the entry is obsolete.
      guard
        let bookmarkId = UUID(uuidString: item.bookmarkId),
        let bookmark = try? await database.epubBookmark(
          instanceId: instanceId, bookId: bookId, bookmarkId: bookmarkId)
      else {
        try await database.clearPendingEpubBookmark(
          instanceId: instanceId, bookId: bookId, bookmarkId: item.bookmarkId)
        return
      }
      guard let body = EpubBookmarkMapping.locationBody(from: bookmark) else {
        logger.info("⏭️ Dropped EPUB bookmark without a chapter href: \(item.bookmarkId)")
        try await database.clearPendingEpubBookmark(
          instanceId: instanceId, bookId: bookId, bookmarkId: item.bookmarkId)
        return
      }
      // The list fetch that follows every replay writes the server-owned
      // metadata (modifiedAt) back into the cache, so the response row is not
      // applied separately — mirroring it here would race a queued delete.
      _ = try await EpubBookmarkService.saveBookmark(
        bookId: bookId, bookmarkId: item.bookmarkId, location: body)
    }
  }

  private func supportsRemote(instanceId: String) -> Bool {
    guard AppConfig.current.instanceId == instanceId else { return false }
    guard !AppConfig.isOffline else { return false }
    return AppConfig.capabilities.supports(.epubBookmarks)
  }
}
