//
// EpubPageProgressionMapper.swift
//
//

import Foundation

/// Maps between page/fraction progress and the server's published WebPub positions.
/// Komga rejects EPUB progressions whose chapter fraction neither equals nor brackets
/// a published position (HTTP 400), so outgoing locators snap to the nearest
/// preceding position for their resource. Local device positions stay unsnapped.
actor EpubPageProgressionMapper {
  static let shared = EpubPageProgressionMapper()

  private static let cacheLimit = 8

  private struct CacheKey: Hashable {
    let instanceId: String
    let bookId: String
  }

  private struct CachedPositions {
    let byPosition: [R2Locator]
    let byHref: [String: [R2Locator]]
  }

  private var cache: [CacheKey: CachedPositions] = [:]
  private var cacheOrder: [CacheKey] = []
  private var inFlight: [CacheKey: Task<CachedPositions?, Error>] = [:]

  private init() {}

  /// A successful lookup without a usable position returns nil. Transport
  /// failures propagate so a scan can retry without losing its cursor.
  func progression(
    bookId: String, progress: ReadProgress, session: InstanceSession
  ) async throws -> R2Progression? {
    guard progress.page > 0, !progress.completed,
      let cached = try await positions(for: bookId, session: session)
    else { return nil }
    let match =
      cached.byPosition.last { ($0.locations?.position ?? Int.max) <= progress.page }
      ?? cached.byPosition.first
    guard let match else { return nil }
    return R2Progression(
      modified: progress.lastModified,
      device: R2Device(id: AppConfig.deviceIdentifier, name: AppConfig.userAgent),
      locator: match
    )
  }

  /// Snaps an outgoing progression's chapter fraction to the server's position grid
  /// so every page of every chapter (including short single-position chapters and
  /// chapter ends) matches a locator Komga accepts. Falls back to clamping fractions
  /// when positions are unavailable.
  func snapForUpload(_ progression: R2Progression, bookId: String, session: InstanceSession) async -> R2Progression {
    let clamped = Self.clampingFractions(progression)
    guard !AppConfig.isOffline,
      let chapterProgress = clamped.locator.locations?.progression,
      let cached = try? await positions(for: bookId, session: session)
    else { return clamped }

    let key = Self.normalizedHref(clamped.locator.href)
    let match: R2Locator?
    if let candidates = cached.byHref[key], !candidates.isEmpty {
      match =
        candidates.last(where: { ($0.locations?.progression ?? 0) <= chapterProgress })
        ?? candidates.first
    } else if let totalProgression = clamped.locator.locations?.totalProgression, totalProgression >= 1 {
      match = cached.byPosition.last
    } else {
      match = nil
    }
    guard let match else { return clamped }

    let locations = R2Locator.Location(
      fragments: nil,
      progression: match.locations?.progression ?? chapterProgress,
      position: match.locations?.position,
      totalProgression: match.locations?.totalProgression ?? clamped.locator.locations?.totalProgression
    )
    let locator = R2Locator(
      href: match.href,
      type: match.type.isEmpty ? clamped.locator.type : match.type,
      title: clamped.locator.title,
      locations: locations,
      text: nil,
      koboSpan: match.koboSpan
    )
    return R2Progression(modified: clamped.modified, device: clamped.device, locator: locator)
  }

  private func positions(for bookId: String, session: InstanceSession) async throws -> CachedPositions? {
    try Task.checkCancellation()
    try session.requireActive()
    guard !bookId.isEmpty, !session.isLocal else { return nil }
    guard !AppConfig.isOffline else { throw APIError.offline }
    let key = CacheKey(instanceId: session.instanceId, bookId: bookId)
    if let cached = cache[key] {
      touchCacheKey(key)
      return cached
    }

    let task: Task<CachedPositions?, Error>
    if let existing = inFlight[key] {
      task = existing
    } else {
      task = Task {
        guard let positions = try await BookService.getWebPubPositions(bookId: bookId, session: session)
        else { return nil }
        let ordered = positions.positions.filter { $0.locations?.position != nil }
          .sorted { ($0.locations?.position ?? 0) < ($1.locations?.position ?? 0) }
        var byHref = Dictionary(grouping: positions.positions.filter { $0.locations?.progression != nil }) {
          Self.normalizedHref($0.href)
        }
        for href in byHref.keys {
          byHref[href]?.sort { ($0.locations?.progression ?? 0) < ($1.locations?.progression ?? 0) }
        }
        return CachedPositions(byPosition: ordered, byHref: byHref)
      }
      inFlight[key] = task
    }
    defer { if inFlight[key] == task { inFlight.removeValue(forKey: key) } }
    let result = try await task.value
    try session.requireActive()
    try Task.checkCancellation()
    if let result, !result.byPosition.isEmpty { store(result, for: key) }
    return result
  }

  private func store(_ positions: CachedPositions, for key: CacheKey) {
    cache[key] = positions
    touchCacheKey(key)
    while cacheOrder.count > Self.cacheLimit, let oldest = cacheOrder.first {
      cacheOrder.removeFirst()
      cache.removeValue(forKey: oldest)
    }
  }

  private func touchCacheKey(_ key: CacheKey) {
    cacheOrder.removeAll { $0 == key }
    cacheOrder.append(key)
  }

  nonisolated private static func clampingFractions(_ progression: R2Progression) -> R2Progression {
    guard let locations = progression.locator.locations else { return progression }
    let chapterProgression = locations.progression.map { min(max($0, 0), 1) }
    let totalProgression = locations.totalProgression.map { min(max($0, 0), 1) }
    guard chapterProgression != locations.progression || totalProgression != locations.totalProgression else {
      return progression
    }
    let clampedLocations = R2Locator.Location(
      fragments: locations.fragments,
      progression: chapterProgression,
      position: locations.position,
      totalProgression: totalProgression
    )
    let locator = R2Locator(
      href: progression.locator.href,
      type: progression.locator.type,
      title: progression.locator.title,
      locations: clampedLocations,
      text: progression.locator.text,
      koboSpan: progression.locator.koboSpan
    )
    return R2Progression(modified: progression.modified, device: progression.device, locator: locator)
  }

  nonisolated private static func normalizedHref(_ href: String) -> String {
    var trimmed = href.trimmingCharacters(in: .whitespacesAndNewlines)
    if let range = trimmed.range(of: "/resource/", options: .backwards) {
      trimmed = String(trimmed[range.upperBound...])
    }
    if let components = URLComponents(string: trimmed), !components.path.isEmpty {
      return components.path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
    }
    let withoutFragment = trimmed.split(separator: "#", maxSplits: 1).first.map(String.init) ?? trimmed
    let decoded = withoutFragment.removingPercentEncoding ?? withoutFragment
    return decoded.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
  }
}
