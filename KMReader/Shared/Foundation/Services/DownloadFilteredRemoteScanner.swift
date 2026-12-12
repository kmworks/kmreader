//
// DownloadFilteredRemoteScanner.swift
//
//

import Foundation

/// Walks remote pages at a fixed server page size and keeps only IDs matching a
/// local download-status filter, so server offsets stay aligned across loads.
nonisolated enum DownloadFilteredRemoteScanner {
  static let serverPageSize = 200
  private static let maxScansAfterFirstMatch = 5

  static func scan<T: Codable & Sendable>(
    startPage: Int,
    targetCount: Int,
    fetchPage: (Int, Int) async throws -> Page<T>,
    matchingIDs: ([String]) async throws -> [String],
    id: (T) -> String
  ) async throws -> (ids: [String], nextPage: Int, moreAvailable: Bool) {
    var collected: [String] = []
    var seen = Set<String>()
    var pageIndex = max(0, startPage)
    var scansAfterMatch = 0
    let limit = max(1, targetCount)

    while true {
      try Task.checkCancellation()
      let page = try await fetchPage(pageIndex, serverPageSize)
      let matched = try await matchingIDs(page.content.map(id))
      for itemID in matched where seen.insert(itemID).inserted {
        collected.append(itemID)
        if collected.count >= limit { break }
      }
      pageIndex += 1

      let reachedEnd = page.last || page.content.isEmpty
      if collected.count >= limit || reachedEnd {
        return (collected, pageIndex, !reachedEnd)
      }
      if !collected.isEmpty {
        scansAfterMatch += 1
        if scansAfterMatch >= maxScansAfterFirstMatch {
          return (collected, pageIndex, true)
        }
      }
    }
  }
}
