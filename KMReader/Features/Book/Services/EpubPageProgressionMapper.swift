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

  private static let logger = AppLogger(.sync)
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
  private var inFlight: [CacheKey: Task<CachedPositions?, Never>] = [:]

  private init() {}

  /// Maps a page-based server read progress to a Readium progression using the
  /// WebPub positions endpoint. Used when the server stores page-based progress
  /// (KOReader/Kindle sync, paged readers, web UI) and the progression endpoint
  /// answers with an empty locator. Returns nil when the page cannot be mapped,
  /// in which case callers must treat the position as unknown rather than
  /// falling back to the first page.
  func progression(bookId: String, page: Int) async -> R2Progression? {
    guard !AppConfig.isOffline else { return nil }
    guard let cached = await positions(for: bookId) else { return nil }

    let candidates = cached.byPosition.compactMap { locator -> (position: Int, locator: R2Locator)? in
      guard let position = locator.locations?.position else { return nil }
      return (position, locator)
    }
    guard !candidates.isEmpty else { return nil }

    let sorted = candidates.sorted { $0.position < $1.position }
    guard let match = sorted.last(where: { $0.position <= page }) ?? sorted.first else {
      return nil
    }

    return R2Progression(
      modified: Date(),
      device: R2Device(
        id: AppConfig.deviceIdentifier,
        name: AppConfig.userAgent
      ),
      locator: match.locator
    )
  }

  /// Snaps an outgoing progression's chapter fraction to the server's position grid
  /// so every page of every chapter (including short single-position chapters and
  /// chapter ends) matches a locator Komga accepts. Falls back to clamping fractions
  /// when positions are unavailable.
  func snapForUpload(_ progression: R2Progression, bookId: String) async -> R2Progression {
    let clamped = Self.clampingFractions(progression)
    guard !AppConfig.isOffline,
      let chapterProgress = clamped.locator.locations?.progression,
      let cached = await positions(for: bookId)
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

  private func positions(for bookId: String) async -> CachedPositions? {
    guard !bookId.isEmpty else { return nil }
    let instanceId = AppConfig.current.instanceId
    guard !instanceId.isEmpty, instanceId != LocalInstance.instanceId else { return nil }
    let key = CacheKey(instanceId: instanceId, bookId: bookId)

    if let cached = cache[key] {
      touchCacheKey(key)
      return cached
    }

    let task: Task<CachedPositions?, Never>
    if let existing = inFlight[key] {
      task = existing
    } else {
      let newTask = Task<CachedPositions?, Never> {
        do {
          let positions = try await BookService.getWebPubPositions(bookId: bookId)
          var byHref: [String: [R2Locator]] = [:]
          for locator in positions.positions {
            guard locator.locations?.progression != nil else { continue }
            byHref[Self.normalizedHref(locator.href), default: []].append(locator)
          }
          for href in byHref.keys {
            byHref[href]?.sort { ($0.locations?.progression ?? 0) < ($1.locations?.progression ?? 0) }
          }
          return CachedPositions(byPosition: positions.positions, byHref: byHref)
        } catch {
          Self.logger.warning(
            "⚠️ [Progress/Epub] Failed to fetch WebPub positions: book=\(bookId), error=\(error.localizedDescription)"
          )
          return nil
        }
      }
      inFlight[key] = newTask
      task = newTask
    }

    let result = await task.value
    if inFlight[key] == task {
      inFlight.removeValue(forKey: key)
    }
    guard let result else { return nil }
    if !result.byPosition.isEmpty, AppConfig.current.instanceId == instanceId {
      store(result, for: key)
    }
    guard !Task.isCancelled, AppConfig.current.instanceId == instanceId else { return nil }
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
