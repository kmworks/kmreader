//
// DownloadInfo.swift
//
//

import Foundation

nonisolated enum DownloadContentKind: Equatable, Sendable {
  case pages
  case archiveImages(DownloadedImageArchiveFormat)
  case epubWebPub
  case epubDivina
  case pdf

  static func resolve(
    url: String,
    mediaType: String,
    mediaProfile: MediaProfile?,
    epubDivinaCompatible: Bool
  ) -> DownloadContentKind {
    if let archiveFormat = archiveFormat(url: url, mediaType: mediaType) {
      return .archiveImages(archiveFormat)
    }
    switch mediaProfile ?? .unknown {
    case .pdf:
      return .pdf
    case .epub:
      return epubDivinaCompatible ? .epubDivina : .epubWebPub
    case .divina, .unknown:
      return .pages
    }
  }

  private static func archiveFormat(
    url: String, mediaType: String
  ) -> DownloadedImageArchiveFormat? {
    if let urlExtension = URL(string: url)?.pathExtension.lowercased(),
      let archiveFormat = DownloadedImageArchiveFormat(fileExtension: urlExtension)
    {
      return archiveFormat
    }

    let normalizedMediaType =
      mediaType
      .split(separator: ";")
      .first?
      .trimmingCharacters(in: .whitespacesAndNewlines)
      .lowercased()

    switch normalizedMediaType {
    case "application/vnd.comicbook+zip", "application/x-cbz", "application/zip":
      return .cbz
    case "application/vnd.comicbook-rar", "application/x-cbr", "application/vnd.rar",
      "application/x-rar-compressed":
      return .cbr
    default:
      return nil
    }
  }
}

nonisolated enum DownloadedImageArchiveFormat: Equatable, Sendable {
  case cbz
  case cbr

  init?(fileExtension: String) {
    switch fileExtension.lowercased() {
    case "cbz":
      self = .cbz
    case "cbr":
      self = .cbr
    default:
      return nil
    }
  }

  var fileName: String {
    switch self {
    case .cbz:
      return "book.cbz"
    case .cbr:
      return "book.cbr"
    }
  }
}

/// Simple Sendable struct for download info.
nonisolated struct DownloadInfo: Sendable {
  let bookId: String
  let seriesTitle: String?
  let bookInfo: String
  let kind: DownloadContentKind
}
