//
// EpubBookmarkSyncService.swift
//
//

import Foundation

extension Notification.Name {
  static let epubBookmarksDidChange = Notification.Name("EpubBookmarksDidChange")
}

/// Reconciles the local EPUB bookmark cache with kmrs.
///
/// The server owns the list on instances that advertise `epubBookmarks`, while
/// the local rows remain what the reader renders. Local writes land in GRDB
/// together with an outbox entry; each book's reconcile drains that outbox
/// first and only then replaces the cache with the server list, and only while
/// the outbox is still empty. Each book has at most one active loop, coalescing
/// concurrent callers into at most one follow-up pass.
actor EpubBookmarkSyncService {
  static let shared = EpubBookmarkSyncService()

  private struct BookKey: Hashable {
    let instanceId: String
    let bookId: String
  }

  private struct BookRun {
    var needsRerun = false
    let task: Task<Void, Never>
  }

  private let logger = AppLogger(.sync)
  private var runs: [BookKey: BookRun] = [:]

  private init() {}

  /// Starts a reconcile for the book, or marks the active one to run once more.
  func reconcile(instanceId: String, bookId: String) {
    _ = scheduleRun(instanceId: instanceId, bookId: bookId)
  }

  /// Flushes queued bookmark writes for the instance when the app comes back
  /// online or returns to the foreground. Books reconcile independently, so an
  /// open reader is never queued behind other books.
  func replayAllPending(instanceId: String) async {
    guard supportsRemote(instanceId: instanceId),
      let database = await DatabaseOperator.databaseIfConfigured(),
      let bookIds = try? await database.pendingEpubBookmarkBookIds(instanceId: instanceId),
      !bookIds.isEmpty
    else { return }

    logger.info("🔄 Replaying queued EPUB bookmarks for \(bookIds.count) book(s)")
    let tasks = bookIds.compactMap { bookId in
      scheduleRun(instanceId: instanceId, bookId: bookId)
    }
    for task in tasks {
      await task.value
    }
  }

  private func scheduleRun(instanceId: String, bookId: String) -> Task<Void, Never>? {
    guard supportsRemote(instanceId: instanceId) else { return nil }
    let key = BookKey(instanceId: instanceId, bookId: bookId)
    if var existing = runs[key] {
      existing.needsRerun = true
      runs[key] = existing
      return existing.task
    }
    let task = Task {
      await self.runLoop(key: key)
    }
    runs[key] = BookRun(needsRerun: false, task: task)
    return task
  }

  private func runLoop(key: BookKey) async {
    defer { runs[key] = nil }
    while !Task.isCancelled, supportsRemote(instanceId: key.instanceId) {
      runs[key]?.needsRerun = false
      await reconcileBook(instanceId: key.instanceId, bookId: key.bookId)
      if runs[key]?.needsRerun != true { break }
    }
  }

  // MARK: - Book reconcile

  private func reconcileBook(instanceId: String, bookId: String) async {
    guard
      supportsRemote(instanceId: instanceId),
      let database = await DatabaseOperator.databaseIfConfigured()
    else { return }

    let seed = await seedIfNeeded(database: database, instanceId: instanceId, bookId: bookId)
    guard seed.ready else { return }
    let replay = await replayPending(database: database, instanceId: instanceId, bookId: bookId)
    guard replay.drained, !Task.isCancelled, supportsRemote(instanceId: instanceId) else { return }

    let remote: [EpubBookmarkDto]
    if let seedSnapshot = seed.snapshot, !replay.sentAny {
      remote = seedSnapshot
    } else {
      do {
        remote = try await EpubBookmarkService.fetchBookmarks(bookId: bookId)
      } catch {
        // A failed fetch must not look like "the server has no bookmarks".
        logger.warning(
          "⚠️ EPUB bookmark list failed for book \(bookId): \(error.localizedDescription)")
        return
      }
    }
    guard !Task.isCancelled, supportsRemote(instanceId: instanceId) else { return }

    let bookmarks = remote.compactMap { $0.toBookmark(instanceId: instanceId, bookId: bookId) }
    do {
      let replaced = try await database.replaceEpubBookmarksIfIdle(
        instanceId: instanceId,
        bookId: bookId,
        bookmarks: bookmarks
      )
      if replaced {
        await notifyBookmarksDidChange(instanceId: instanceId, bookId: bookId)
      } else {
        logger.debug("Deferred EPUB bookmark replace for book \(bookId): unseeded or queued writes remain")
      }
    } catch {
      logger.error("Failed to replace EPUB bookmarks for book \(bookId): \(error)")
    }
  }

  /// The first successful reconcile offers local-only rows to the server instead
  /// of letting the authoritative replace delete them, then records the book as
  /// seeded so a deliberately emptied server list is never re-seeded. `ready` is
  /// false when the book is still unseeded, so the caller stops before touching
  /// the cache; `snapshot` carries the fetched list when nothing needed uploading.
  private func seedIfNeeded(
    database: DatabaseOperator,
    instanceId: String,
    bookId: String
  ) async -> (ready: Bool, snapshot: [EpubBookmarkDto]?) {
    do {
      guard try await database.epubBookmarksAreSeeded(instanceId: instanceId, bookId: bookId) == false
      else { return (true, nil) }
      let local = try await database.fetchEpubBookmarks(instanceId: instanceId, bookId: bookId)
      let remote = try await EpubBookmarkService.fetchBookmarks(bookId: bookId)
      guard supportsRemote(instanceId: instanceId) else { return (false, nil) }

      let remoteIds = Set(remote.compactMap { UUID(uuidString: $0.id) })
      let uploads = local.filter { candidate in
        !remoteIds.contains(candidate.id) && EpubBookmarkLocationBody(bookmark: candidate) != nil
      }
      try await database.seedEpubBookmarks(instanceId: instanceId, bookId: bookId, uploads: uploads)
      if !uploads.isEmpty {
        logger.info("Seeded \(uploads.count) local EPUB bookmark(s) for book \(bookId)")
        return (true, nil)
      }
      return (true, remote)
    } catch let error as APIError {
      // Leave the book unseeded so the next reconcile retries the comparison.
      logger.warning("⚠️ EPUB bookmark seed fetch failed for book \(bookId): \(error.localizedDescription)")
      return (false, nil)
    } catch {
      logger.error("Failed to seed EPUB bookmarks for book \(bookId): \(error)")
      return (false, nil)
    }
  }

  /// Drains the book's outbox oldest-first. Returns `drained == false` whenever
  /// the queue could not be emptied, so the caller keeps the local cache
  /// untouched instead of replacing it from a server that has not accepted our
  /// writes yet.
  private func replayPending(
    database: DatabaseOperator,
    instanceId: String,
    bookId: String
  ) async -> (drained: Bool, sentAny: Bool) {
    var sentAny = false
    while !Task.isCancelled, supportsRemote(instanceId: instanceId) {
      let item: PendingEpubBookmark?
      do {
        item = try await database.nextPendingEpubBookmark(instanceId: instanceId, bookId: bookId)
      } catch {
        logger.error("Failed to read queued EPUB bookmarks for book \(bookId): \(error)")
        return (false, sentAny)
      }
      guard let item else { return (true, sentAny) }

      do {
        let sent = try await replay(item, database: database, instanceId: instanceId, bookId: bookId)
        sentAny = sentAny || sent
        try await database.clearPendingEpubBookmark(matching: item)
      } catch {
        if EpubBookmarkService.isPermanentRejection(error) {
          logger.warning(
            "⏭️ Dropped rejected EPUB bookmark \(item.operation.rawValue) \(item.bookmarkId): \(error)"
          )
          try? await database.clearPendingEpubBookmark(matching: item)
          return (false, sentAny)
        }
        logger.warning(
          "⚠️ Keeping queued EPUB bookmark \(item.operation.rawValue) \(item.bookmarkId): \(error)"
        )
        return (false, sentAny)
      }
    }
    return (false, sentAny)
  }

  private func replay(
    _ item: PendingEpubBookmark,
    database: DatabaseOperator,
    instanceId: String,
    bookId: String
  ) async throws -> Bool {
    switch item.operation {
    case .delete:
      try await EpubBookmarkService.deleteBookmark(bookId: bookId, bookmarkId: item.bookmarkId)
      return true

    case .upsert:
      guard let bookmarkId = UUID(uuidString: item.bookmarkId) else { return false }
      // The row itself is the payload. A missing row means the bookmark was
      // removed without queueing a remote delete, so the upsert is obsolete.
      guard
        let bookmark = try await database.epubBookmark(
          instanceId: instanceId, bookId: bookId, bookmarkId: bookmarkId)
      else { return false }
      guard let body = EpubBookmarkLocationBody(bookmark: bookmark) else {
        logger.warning("⏭️ Skipped EPUB bookmark with an unusable chapter href: \(item.bookmarkId)")
        return false
      }
      _ = try await EpubBookmarkService.saveBookmark(
        bookId: bookId, bookmarkId: item.bookmarkId, location: body)
      return true
    }
  }

  private func notifyBookmarksDidChange(instanceId: String, bookId: String) async {
    await MainActor.run {
      NotificationCenter.default.post(
        name: .epubBookmarksDidChange,
        object: nil,
        userInfo: ["instanceId": instanceId, "bookId": bookId]
      )
    }
  }

  private func supportsRemote(instanceId: String) -> Bool {
    guard AppConfig.current.instanceId == instanceId else { return false }
    guard !AppConfig.isOffline else { return false }
    return AppConfig.capabilities.supports(.epubBookmarks)
  }
}
