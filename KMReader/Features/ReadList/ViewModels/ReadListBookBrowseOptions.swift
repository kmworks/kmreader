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
  var metadataFilter: MetadataFilterConfig = MetadataFilterConfig()

  /// Whether a pure reading-progress change can alter list membership.
  /// Read lists have fixed manual ordering, so only read-status filters
  /// make the ID list sensitive to progress changes.
  var isSensitiveToReadingProgress: Bool {
    !includeReadStatuses.isEmpty || !excludeReadStatuses.isEmpty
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
      "metadataFilter": metadataFilter.rawValue,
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
    self.metadataFilter =
      MetadataFilterConfig(rawValue: dict["metadataFilter"] ?? "") ?? MetadataFilterConfig()
  }

  init() {}
}
