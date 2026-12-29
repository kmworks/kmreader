//
// DatabaseOperator+DownloadFilter.swift
//
//

import Foundation
import GRDB

extension DatabaseOperator {
  nonisolated static func seriesDownloadStatusSQL(_ filter: BrowseDownloadFilter) -> String? {
    switch filter {
    case .all:
      return nil
    case .downloaded:
      return "(download_status_raw = 'downloaded' OR (books_count > 0 AND downloaded_books >= books_count))"
    case .partiallyDownloaded:
      return
        "(downloaded_books > 0 AND download_status_raw != 'downloaded' AND (books_count <= 0 OR downloaded_books < books_count))"
    case .notDownloaded:
      return "(downloaded_books <= 0 AND pending_books <= 0 AND download_status_raw != 'downloaded')"
    }
  }

  nonisolated static func bookDownloadStatusSQL(_ filter: BrowseDownloadFilter) -> String? {
    switch filter {
    case .all, .partiallyDownloaded:
      return nil
    case .downloaded:
      return "download_status_raw = 'downloaded'"
    case .notDownloaded:
      return "download_status_raw != 'downloaded'"
    }
  }

  nonisolated static func matchesSeriesDownloadFilter(
    _ series: KomgaSeries, filter: BrowseDownloadFilter
  ) -> Bool {
    switch filter {
    case .all:
      return true
    case .downloaded:
      return series.downloadStatusRaw == "downloaded"
        || (series.booksCount > 0 && series.downloadedBooks >= series.booksCount)
    case .partiallyDownloaded:
      return series.downloadedBooks > 0
        && series.downloadStatusRaw != "downloaded"
        && (series.booksCount <= 0 || series.downloadedBooks < series.booksCount)
    case .notDownloaded:
      return series.downloadedBooks <= 0 && series.pendingBooks <= 0
        && series.downloadStatusRaw != "downloaded"
    }
  }

  nonisolated static func matchesBookDownloadFilter(
    _ book: KomgaBook, filter: BrowseDownloadFilter
  ) -> Bool {
    switch filter {
    case .all, .partiallyDownloaded:
      return true
    case .downloaded:
      return book.downloadStatusRaw == "downloaded"
    case .notDownloaded:
      return book.downloadStatusRaw != "downloaded"
    }
  }

  /// Keeps the input order; remote pages are upserted into GRDB before filtering.
  func filterSeriesIds(
    _ ids: [String], matching filter: BrowseDownloadFilter, instanceId: String
  ) throws -> [String] {
    guard let predicate = Self.seriesDownloadStatusSQL(filter), !ids.isEmpty, !instanceId.isEmpty
    else { return ids }
    return try read { db in
      let placeholders = Array(repeating: "?", count: ids.count).joined(separator: ",")
      let sql = """
        SELECT series_id FROM \(KomgaSeries.databaseTableName)
        WHERE instance_id = ? AND series_id IN (\(placeholders)) AND \(predicate)
        """
      let matched = try Set(
        String.fetchAll(db, sql: sql, arguments: StatementArguments([instanceId] + ids)))
      return ids.filter { matched.contains($0) }
    }
  }

  /// Keeps the input order; remote pages are upserted into GRDB before filtering.
  /// IDs among `ids` that are cancellable download tasks (pending, downloading, or
  /// failed), excluding untouched books.
  func filterDownloadTaskBookIds(_ ids: [String], instanceId: String) throws -> [String] {
    guard !ids.isEmpty, !instanceId.isEmpty else { return [] }
    return try read { db in
      let placeholders = Array(repeating: "?", count: ids.count).joined(separator: ",")
      let sql = """
        SELECT book_id FROM \(KomgaBook.databaseTableName)
        WHERE instance_id = ? AND book_id IN (\(placeholders))
          AND download_status_raw IN ('pending', 'downloading', 'failed')
        """
      let matched = try Set(
        String.fetchAll(db, sql: sql, arguments: StatementArguments([instanceId] + ids)))
      return ids.filter { matched.contains($0) }
    }
  }

  func filterBookIds(
    _ ids: [String], matching filter: BrowseDownloadFilter, instanceId: String
  ) throws -> [String] {
    guard let predicate = Self.bookDownloadStatusSQL(filter), !ids.isEmpty, !instanceId.isEmpty
    else { return ids }
    return try read { db in
      let placeholders = Array(repeating: "?", count: ids.count).joined(separator: ",")
      let sql = """
        SELECT book_id FROM \(KomgaBook.databaseTableName)
        WHERE instance_id = ? AND book_id IN (\(placeholders)) AND \(predicate)
        """
      let matched = try Set(
        String.fetchAll(db, sql: sql, arguments: StatementArguments([instanceId] + ids)))
      return ids.filter { matched.contains($0) }
    }
  }
}
