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

  /// Returns the next matches after `cursor`, at most `targetCount` of them.
  ///
  /// - Parameter coveredPages: Server pages a loaded list was built from. A refresh
  ///   passes them to read at least that far again, because stopping early between
  ///   rare matches would drop the rows after that point.
  /// - Parameter excluding: IDs the list already shows. Load-more passes them so
  ///   matches buffered before an offline detour (where local paging advanced past
  ///   them) are skipped instead of returned as an all-duplicate page that stalls
  ///   pagination.
  static func scan<T: Codable & Sendable>(
    session: InstanceSession = .current,
    from cursor: DownloadFilteredScanCursor = DownloadFilteredScanCursor(),
    coveredPages: Int = 0,
    excluding loadedIDs: Set<String> = [],
    targetCount: Int,
    fetchPage: (CatalogScan, Int, Int) async throws -> Page<T>,
    matchingIDs: ([String]) async throws -> [String],
    id: (T) -> String
  ) async throws -> (ids: [String], cursor: DownloadFilteredScanCursor) {
    try await CatalogScan.read(session: session) { scan in
      let limit = max(1, targetCount)
      var cursor = cursor
      // Download states may have changed since these were set aside.
      let buffered = try await matchingIDs(cursor.remainingIDs)
      var seen = Set(buffered)
      var matches = buffered.filter { !loadedIDs.contains($0) }
      var scansAfterMatch = 0

      while matches.count < limit, !cursor.reachedEnd,
        cursor.nextPage < coveredPages || scansAfterMatch < maxScansAfterFirstMatch
      {
        try Task.checkCancellation()
        let page = try await fetchPage(scan, cursor.nextPage, serverPageSize)
        let pageMatches = try await matchingIDs(page.content.map(id))
        matches += pageMatches.filter { !loadedIDs.contains($0) && seen.insert($0).inserted }
        cursor.nextPage += 1
        cursor.reachedEnd = page.last || page.content.isEmpty
        if !matches.isEmpty {
          scansAfterMatch += 1
        }
      }

      cursor.remainingIDs = Array(matches.dropFirst(limit))
      try await DatabaseOperator.database().validate(scan.snapshot)
      return (Array(matches.prefix(limit)), cursor)
    }
  }
}
