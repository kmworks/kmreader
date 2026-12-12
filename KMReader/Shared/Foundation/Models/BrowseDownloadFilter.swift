//
// BrowseDownloadFilter.swift
//
//

import Foundation

nonisolated enum BrowseDownloadFilter: String, CaseIterable, Sendable {
  case all
  case downloaded
  case partiallyDownloaded
  case notDownloaded

  static let seriesCases: [BrowseDownloadFilter] = [
    .all, .downloaded, .partiallyDownloaded, .notDownloaded,
  ]
  static let bookCases: [BrowseDownloadFilter] = [.all, .downloaded, .notDownloaded]

  var displayName: String {
    switch self {
    case .all:
      return String(localized: "All")
    case .downloaded:
      return String(localized: "Downloaded")
    case .partiallyDownloaded:
      return String(localized: "Partially Downloaded")
    case .notDownloaded:
      return String(localized: "Not Downloaded")
    }
  }

  var icon: String {
    switch self {
    case .all, .notDownloaded:
      return AppIcon.download
    case .downloaded:
      return AppIcon.downloaded
    case .partiallyDownloaded:
      return AppIcon.downloadPartial
    }
  }
}
