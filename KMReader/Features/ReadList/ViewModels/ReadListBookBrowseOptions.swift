//
// ReadListBookBrowseOptions.swift
//
//

import Foundation
import SwiftUI

nonisolated struct ReadListBookBrowseOptions: Equatable, RawRepresentable, Sendable {
  typealias RawValue = String

  var includeReadStatuses: Set<ReadStatus> = []
  var excludeReadStatuses: Set<ReadStatus> = []
  var oneshotFilter: TriStateFilter<BoolTriStateFlag> = TriStateFilter()
  var deletedFilter: TriStateFilter<BoolTriStateFlag> = TriStateFilter()
  var downloadFilter: BrowseDownloadFilter = .all
  var metadataFilter: MetadataFilterConfig = MetadataFilterConfig()
  var sortField: BookSortField = .releaseDate
  var sortDirection: SortDirection = .ascending

  var sortString: String {
    "\(sortField.rawValue),\(sortDirection.rawValue)"
  }

  var sortQueryValues: [String] {
    sortField.serverSortKeys.map { "\($0),\(sortDirection.rawValue)" }
  }

  /// Ordered read lists keep their manual ordering; unordered ones also
  /// reorder when sorting by last read date.
  func isSensitiveToReadingProgress(ordered: Bool) -> Bool {
    (!ordered && sortField == .dateRead)
      || !includeReadStatuses.isEmpty || !excludeReadStatuses.isEmpty
  }

  /// Local Mode ignores the persisted download filter, so callers there pass
  /// `includeDownloadFilter: false` to match the effective query.
  func hasActiveFilters(includeDownloadFilter: Bool = true) -> Bool {
    var unfiltered = Self()
    unfiltered.sortField = sortField
    unfiltered.sortDirection = sortDirection
    if !includeDownloadFilter {
      unfiltered.downloadFilter = downloadFilter
    }
    return self != unfiltered
  }

  var rawValue: String {
    let dict: [String: String] = [
      "includeReadStatuses": includeReadStatuses.map { $0.rawValue }.sorted().joined(
        separator: ","
      ),
      "excludeReadStatuses": excludeReadStatuses.map { $0.rawValue }.sorted().joined(
        separator: ","
      ),
      "oneshotFilter": oneshotFilter.storageValue,
      "deletedFilter": deletedFilter.storageValue,
      "downloadFilter": downloadFilter.rawValue,
      "metadataFilter": metadataFilter.rawValue,
      "sortField": sortField.rawValue,
      "sortDirection": sortDirection.rawValue,
    ]
    if let data = try? JSONSerialization.data(withJSONObject: dict, options: [.sortedKeys]),
      let json = String(data: data, encoding: .utf8)
    {
      return json
    }
    return "{}"
  }

  init?(rawValue: String) {
    guard !rawValue.isEmpty else {
      return nil
    }
    guard let data = rawValue.data(using: .utf8),
      let dict = try? JSONSerialization.jsonObject(with: data) as? [String: String]
    else {
      return nil
    }
    let includeRaw = dict["includeReadStatuses"] ?? ""
    let excludeRaw = dict["excludeReadStatuses"] ?? ""
    self.includeReadStatuses = Set(
      includeRaw.split(separator: ",").compactMap { ReadStatus(rawValue: String($0)) })
    self.excludeReadStatuses = Set(
      excludeRaw.split(separator: ",").compactMap { ReadStatus(rawValue: String($0)) })

    self.oneshotFilter = TriStateFilter.decode(dict["oneshotFilter"])
    self.deletedFilter = TriStateFilter.decode(dict["deletedFilter"])
    self.downloadFilter = BrowseDownloadFilter(rawValue: dict["downloadFilter"] ?? "") ?? .all
    self.metadataFilter =
      MetadataFilterConfig(rawValue: dict["metadataFilter"] ?? "") ?? MetadataFilterConfig()
    self.sortField = BookSortField(rawValue: dict["sortField"] ?? "") ?? .releaseDate
    self.sortDirection = SortDirection(rawValue: dict["sortDirection"] ?? "") ?? .ascending
  }

  init() {}
}

extension ReadListBookBrowseOptions {
  /// Search filters for the unordered read list query on `/api/v1/books/list`.
  nonisolated func toSearchFilters() -> BookSearchFilters {
    BookSearchFilters(
      includeReadStatuses: Array(includeReadStatuses),
      excludeReadStatuses: Array(excludeReadStatuses),
      oneshot: oneshotFilter.effectiveBool,
      deleted: deletedFilter.effectiveBool,
      authors: metadataFilter.authors,
      authorsLogic: metadataFilter.authorsLogic,
      tags: metadataFilter.tags,
      tagsLogic: metadataFilter.tagsLogic
    )
  }
}
