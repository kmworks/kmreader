//
// LocalMetadataExtractor.swift
//
//

import Foundation
import PDFKit
import UniformTypeIdentifiers

/// Extracts catalog metadata from local CBZ/CBR archives and PDF files off-main.
nonisolated enum LocalMetadataExtractor {
  private static let imageExtensions: Set<String> = [
    "jpg", "jpeg", "png", "webp", "gif", "avif", "bmp", "tif", "tiff",
  ]

  @concurrent
  static func extract(
    from fileURL: URL,
    fallbackTitle: String
  ) async throws -> ExtractedLocalBookMetadata {
    let ext = fileURL.pathExtension.lowercased()
    switch ext {
    case "cbz", "zip", "cbr", "rar":
      return try await extractArchive(from: fileURL, fallbackTitle: fallbackTitle)
    case "pdf":
      return try await extractPDF(from: fileURL, fallbackTitle: fallbackTitle)
    case "epub":
      return try await LocalEpubParser.parse(fileURL: fileURL, fallbackTitle: fallbackTitle).metadata
    default:
      throw AppErrorType.operationFailed(message: "Unsupported file format: \(ext)")
    }
  }

  // MARK: - CBZ / CBR

  @concurrent
  private static func extractArchive(
    from fileURL: URL,
    fallbackTitle: String
  ) async throws -> ExtractedLocalBookMetadata {
    try await Task.detached(priority: .userInitiated) {
      let entries = try ArchiveExtractionService.regularArchivePaths(
        in: fileURL,
        normalizePath: BookStorageLayout.normalizeArchivePath
      )

      let imageEntries = entries.filter { normalized, original in
        guard !normalized.hasPrefix("__MACOSX/") else { return false }
        let components = normalized.split(separator: "/")
        guard !components.contains(where: { $0.hasPrefix(".") }) else { return false }
        let ext = (original as NSString).pathExtension.lowercased()
        return imageExtensions.contains(ext)
      }

      guard !imageEntries.isEmpty else {
        throw AppErrorType.dataCorrupted(
          message: "No readable images found in this archive.")
      }

      let sortedPaths = imageEntries.keys.sorted {
        $0.localizedStandardCompare($1) == .orderedAscending
      }

      let pixelSizes =
        (try? ArchiveExtractionService.imagePixelSizes(
          from: fileURL,
          entryPaths: Set(sortedPaths),
          normalizePath: BookStorageLayout.normalizeArchivePath
        )) ?? [:]

      let pages = sortedPaths.enumerated().map { index, normalized -> BookPage in
        let original = imageEntries[normalized] ?? normalized
        let ext = (original as NSString).pathExtension.lowercased()
        let size = pixelSizes[normalized]
        return BookPage(
          number: index + 1,
          fileName: original,
          mediaType: mimeType(forExtension: ext),
          width: size.map { Int($0.width) },
          height: size.map { Int($0.height) },
          sizeBytes: nil,
          size: "",
          downloadURL: nil
        )
      }

      var comicInfo: [String: String] = [:]
      if let infoKey = entries.keys.first(where: {
        $0.caseInsensitiveCompare("ComicInfo.xml") == .orderedSame
      }), let original = entries[infoKey],
        let data = try? ArchiveExtractionService.fileData(from: fileURL, entryPath: original)
      {
        comicInfo = ComicInfoParser.parse(data: data)
      }

      let cleanFallback = cleanTitle(fallbackTitle)
      let title = nonEmpty(comicInfo["Title"]) ?? cleanFallback
      let seriesTitle = nonEmpty(comicInfo["Series"])
      let number = nonEmpty(comicInfo["Number"])
      let numberSort = number.flatMap { Double($0) }.flatMap { $0.isFinite ? $0 : nil }

      var authors: [Author] = []
      for (key, role) in [
        ("Writer", "writer"),
        ("Penciller", "penciller"),
        ("Inker", "inker"),
        ("Colorist", "colorist"),
        ("CoverArtist", "cover"),
        ("Editor", "editor"),
      ] {
        if let name = nonEmpty(comicInfo[key]) {
          authors.append(Author(name: name, role: role))
        }
      }

      let genres = splitList(comicInfo["Genre"])
      let tags = splitList(comicInfo["Tags"])
      let readingDirection: String?
      switch comicInfo["Manga"]?.lowercased() {
      case "yesandrighttoleft":
        readingDirection = ReadingDirection.rtl.rawValue
      case "no":
        readingDirection = ReadingDirection.ltr.rawValue
      default:
        readingDirection = nil
      }

      return ExtractedLocalBookMetadata(
        title: title,
        seriesTitle: seriesTitle,
        number: number,
        numberSort: numberSort,
        summary: nonEmpty(comicInfo["Summary"]),
        authors: authors.sortedByRole(),
        publisher: nonEmpty(comicInfo["Publisher"]),
        genres: genres,
        tags: tags,
        language: nonEmpty(comicInfo["LanguageISO"]),
        readingDirection: readingDirection,
        mediaType: fileURL.pathExtension.lowercased() == "cbr" || fileURL.pathExtension.lowercased() == "rar"
          ? "application/vnd.comicbook-rar" : "application/vnd.comicbook+zip",
        mediaProfile: .divina,
        pages: pages,
        tableOfContents: [],
        collections: ComicInfoParser.collections(from: comicInfo),
        readLists: ComicInfoParser.readLists(from: comicInfo)
      )
    }.value
  }

  // MARK: - PDF

  @concurrent
  private static func extractPDF(
    from fileURL: URL,
    fallbackTitle: String
  ) async throws -> ExtractedLocalBookMetadata {
    try await Task.detached(priority: .userInitiated) {
      guard let document = PDFDocument(url: fileURL), document.pageCount > 0 else {
        throw AppErrorType.dataCorrupted(message: "Unable to open this PDF file.")
      }

      let attributes = document.documentAttributes ?? [:]
      let title =
        nonEmpty(attributes[PDFDocumentAttribute.titleAttribute] as? String)
        ?? cleanTitle(fallbackTitle)
      let author = nonEmpty(attributes[PDFDocumentAttribute.authorAttribute] as? String)
      let subject = nonEmpty(attributes[PDFDocumentAttribute.subjectAttribute] as? String)
      let keywords = (attributes[PDFDocumentAttribute.keywordsAttribute] as? [String]) ?? []

      var pages: [BookPage] = []
      pages.reserveCapacity(document.pageCount)
      for index in 0..<document.pageCount {
        let bounds = document.page(at: index).map { pdfPageSize($0) }
        pages.append(
          BookPage(
            number: index + 1,
            fileName: "page-\(index + 1).png",
            mediaType: "image/png",
            width: bounds.map { Int($0.width.rounded()) },
            height: bounds.map { Int($0.height.rounded()) },
            sizeBytes: nil,
            size: "",
            downloadURL: nil
          )
        )
      }

      return ExtractedLocalBookMetadata(
        title: title,
        seriesTitle: nil,
        number: nil,
        numberSort: nil,
        summary: subject,
        authors: author.map { [Author(name: $0, role: "author")] } ?? [],
        publisher: nil,
        genres: [],
        tags: keywords,
        language: nil,
        readingDirection: nil,
        mediaType: "application/pdf",
        mediaProfile: .pdf,
        pages: pages,
        tableOfContents: buildTableOfContents(from: document)
      )
    }.value
  }

  // MARK: - Helpers

  private static func buildTableOfContents(from document: PDFDocument) -> [ReaderTOCEntry] {
    guard let root = document.outlineRoot else { return [] }
    return (0..<root.numberOfChildren).compactMap { index in
      guard let child = root.child(at: index) else { return nil }
      return buildTOCEntry(from: child, in: document)
    }
  }

  private static func buildTOCEntry(from outline: PDFOutline, in document: PDFDocument)
    -> ReaderTOCEntry?
  {
    let children = (0..<outline.numberOfChildren).compactMap { index -> ReaderTOCEntry? in
      guard let child = outline.child(at: index) else { return nil }
      return buildTOCEntry(from: child, in: document)
    }

    var pageIndex: Int?
    if let destination = outline.destination, let page = destination.page {
      let index = document.index(for: page)
      if index != NSNotFound {
        pageIndex = index
      }
    }
    guard let resolved = pageIndex ?? children.first?.pageIndex else { return nil }
    let title = nonEmpty(outline.label) ?? "Page \(resolved + 1)"
    return ReaderTOCEntry(
      title: title,
      pageIndex: resolved,
      children: children.isEmpty ? nil : children
    )
  }

  /// Display size in points accounting for the page's `/Rotate` entry.
  static func pdfPageSize(_ page: PDFPage) -> CGSize {
    let bounds = page.bounds(for: .mediaBox).standardized
    if page.rotation % 180 != 0 {
      return CGSize(width: bounds.height, height: bounds.width)
    }
    return CGSize(width: bounds.width, height: bounds.height)
  }

  private static func nonEmpty(_ value: String?) -> String? {
    guard let trimmed = value?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty
    else { return nil }
    return trimmed
  }

  private static func cleanTitle(_ fileName: String) -> String {
    let base = (fileName as NSString).deletingPathExtension
    let cleaned = base.replacingOccurrences(of: "_", with: " ")
      .trimmingCharacters(in: .whitespacesAndNewlines)
    return cleaned.isEmpty ? fileName : cleaned
  }

  private static func splitList(_ value: String?) -> [String] {
    guard let value else { return [] }
    var seen = Set<String>()
    return value.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }
      .filter { !$0.isEmpty && seen.insert($0).inserted }
  }

  private static func mimeType(forExtension ext: String) -> String {
    if let utType = UTType(filenameExtension: ext), let mime = utType.preferredMIMEType {
      return mime
    }
    return "image/\(ext == "jpg" ? "jpeg" : ext)"
  }
}
