//
// LocalEpubDivinaAnalyzer.swift
//
//

import Foundation
import SwiftSoup

/// Detects image-only ("comic") EPUBs using the same heuristic as Komga's
/// `EpubExtractor.getDivinaPages`: every spine page present in the archive has
/// at most `letterCountThreshold` characters of body text and resolves to
/// exactly one unique image (after per-page deduplication) declared as an
/// image in the manifest and present in the archive.
nonisolated enum LocalEpubDivinaAnalyzer {
  /// Matches Komga's default `epubDivinaLetterCountThreshold`.
  private static let letterCountThreshold = 15

  static func detectPages(
    fileURL: URL,
    entries: [String: String],
    package: LocalEpubOPFParser.Package,
    manifestById: [String: LocalEpubManifestItem]
  ) -> [BookPage] {
    let spinePaths = package.allSpineIdrefs.compactMap { manifestById[$0]?.decodedPath }
    let pageCount = spinePaths.reduce(into: 0) { count, path in
      if entries[path] != nil { count += 1 }
    }
    guard pageCount > 0 else { return [] }

    var pagesWithImages: [[String]] = []
    pagesWithImages.reserveCapacity(package.allSpineIdrefs.count)

    for idref in package.allSpineIdrefs {
      guard let item = manifestById[idref] else { continue }
      if item.mediaType.lowercased().hasPrefix("image") {
        pagesWithImages.append([item.decodedPath])
        continue
      }

      guard
        let original = entries[item.decodedPath],
        let data = try? ArchiveExtractionService.fileData(from: fileURL, entryPath: original),
        let document = try? SwiftSoup.parseXML(data, "")
      else {
        pagesWithImages.append([])
        continue
      }

      let bodyText = (try? document.body()?.text()) ?? ""
      guard bodyText.count <= letterCountThreshold else { return [] }

      let imgHrefs = ((try? document.getElementsByTag("img")) ?? Elements()).compactMap {
        (try? $0.attr("src")).flatMap { $0.isEmpty ? nil : $0 }
      }
      let svgHrefs = ((try? document.select("svg > image[xlink:href]")) ?? Elements()).compactMap {
        (try? $0.attr("xlink:href")).flatMap { $0.isEmpty ? nil : $0 }
      }

      let pageDir = (item.decodedPath as NSString).deletingLastPathComponent
      let resolved = (imgHrefs + svgHrefs).compactMap {
        LocalEpubXMLSupport.resolveHref($0, relativeTo: pageDir, keepFragment: false)?.decodedPath
      }
      pagesWithImages.append(resolved)
    }

    guard pagesWithImages.count == pageCount else { return [] }

    let imagePaths = pagesWithImages.flatMap { uniquedPreservingOrder($0) }
    guard imagePaths.count == pageCount else { return [] }

    let manifestByPath = Dictionary(
      package.manifestItems.map { ($0.decodedPath, $0) },
      uniquingKeysWith: { first, _ in first }
    )

    let pixelSizes =
      (try? ArchiveExtractionService.imagePixelSizes(
        from: fileURL,
        entryPaths: Set(imagePaths),
        normalizePath: BookStorageLayout.normalizeArchivePath
      )) ?? [:]

    var pages: [BookPage] = []
    pages.reserveCapacity(pageCount)
    for (index, imagePath) in imagePaths.enumerated() {
      guard
        let imageItem = manifestByPath[imagePath],
        imageItem.mediaType.hasPrefix("image/"),
        // Native DIVINA decodes bitmaps via ImageIO and cannot rasterize SVG pages.
        imageItem.mediaType.lowercased() != "image/svg+xml",
        let originalEntry = entries[imagePath]
      else { return [] }

      let size = pixelSizes[imagePath]
      pages.append(
        BookPage(
          number: index + 1,
          fileName: originalEntry,
          mediaType: imageItem.mediaType,
          width: size.map { Int($0.width) },
          height: size.map { Int($0.height) },
          sizeBytes: nil,
          size: "",
          downloadURL: nil
        )
      )
    }
    return pages
  }

  private static func uniquedPreservingOrder(_ paths: [String]) -> [String] {
    var seen = Set<String>()
    return paths.filter { seen.insert($0).inserted }
  }
}
