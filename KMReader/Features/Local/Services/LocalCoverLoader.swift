//
// LocalCoverLoader.swift
//
//

import Foundation
import GRDB
import ImageIO
import PDFKit
import UniformTypeIdentifiers

/// Generates cover thumbnail JPEG data for local-instance books without a server.
nonisolated enum LocalCoverLoader {
  private static let maxCoverDimension: CGFloat = 300

  /// Actor-isolated PDF document cache so jump-sheet thumbnails don't reopen
  /// large PDFs on every page while keeping `PDFDocument` off shared state.
  /// Keyed by path + size + mtime so replacing a file at the same path never
  /// serves a stale document.
  private actor PDFDocumentCache {
    private struct Key: Hashable {
      let path: String
      let fileSize: Int64
      let modificationTime: TimeInterval
      let inode: Int64
    }

    static let shared = PDFDocumentCache()
    private var documents: [Key: PDFDocument] = [:]

    func pageImage(at url: URL, pageIndex: Int, maxDimension: CGFloat) -> CGImage? {
      let attributes = try? FileManager.default.attributesOfItem(atPath: url.path)
      let key = Key(
        path: url.path,
        fileSize: (attributes?[.size] as? NSNumber)?.int64Value ?? 0,
        modificationTime: (attributes?[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0,
        inode: (attributes?[.systemFileNumber] as? NSNumber)?.int64Value ?? 0
      )
      let document: PDFDocument?
      if let cached = documents[key] {
        document = cached
      } else {
        document = PDFDocument(url: url)
        if let document {
          if documents.count >= 4 {
            documents.removeAll(keepingCapacity: true)
          }
          documents[key] = document
        }
      }
      guard let document,
        pageIndex >= 0, pageIndex < document.pageCount,
        let page = document.page(at: pageIndex)
      else { return nil }
      return LocalCoverLoader.renderPageImage(page, maxDimension: maxDimension)
    }

    func evict(path: String) {
      documents = documents.filter { $0.key.path != path }
    }
  }

  /// Remembers EPUBs that have no cover image (keyed by path + size + mtime +
  /// inode) so scrolling past coverless books never re-parses their OPF/ZIP.
  private actor EpubCoverMissCache {
    static let shared = EpubCoverMissCache()
    private static let limit = 128
    private var keys = Set<String>()
    private var order: [String] = []

    func contains(_ key: String) -> Bool { keys.contains(key) }

    func insert(_ key: String) {
      guard keys.insert(key).inserted else { return }
      order.append(key)
      if order.count > Self.limit {
        keys.remove(order.removeFirst())
      }
    }

    func evict(path: String) {
      let prefix = "\(path)|"
      keys = keys.filter { !$0.hasPrefix(prefix) }
      order.removeAll { $0.hasPrefix(prefix) }
    }
  }

  static func evictCachedDocument(path: String) async {
    await PDFDocumentCache.shared.evict(path: path)
    await EpubCoverMissCache.shared.evict(path: path)
  }

  @concurrent
  static func generateCoverData(
    id: String,
    type: ThumbnailType,
    page: Int?
  ) async throws -> Data {
    let instanceId = LocalInstance.instanceId
    guard let database = await DatabaseOperator.databaseIfConfigured() else {
      throw APIError.noServer
    }

    switch type {
    case .page:
      guard let page else { throw AppErrorType.noRenderablePages }
      return try await pageThumbnailData(
        bookId: id, page: page, database: database)

    case .book:
      return try await bookCoverData(bookId: id, database: database)

    case .series:
      let books = try await database.read { db in
        try KomgaBook
          .filter(Column("instance_id") == instanceId && Column("series_id") == id)
          .order(KomgaBook.Columns.metaNumberSort)
          .limit(1)
          .fetchAll(db)
      }
      guard let first = books.first else { throw AppErrorType.resourceNotFound(message: "No books") }
      return try await bookCoverData(bookId: first.bookId, database: database)

    case .collection:
      guard
        let collection = try await database.fetchCollectionDisplayItem(
          collectionId: id, instanceId: instanceId)
      else { throw AppErrorType.resourceNotFound(message: "Collection not found.") }
      for seriesId in collection.seriesIds {
        let books = try await database.read { db in
          try KomgaBook
            .filter(Column("instance_id") == instanceId && Column("series_id") == seriesId)
            .order(KomgaBook.Columns.metaNumberSort)
            .limit(1)
            .fetchAll(db)
        }
        if let first = books.first, let data = try? await bookCoverData(bookId: first.bookId, database: database) {
          return data
        }
      }
      throw AppErrorType.resourceNotFound(message: "No local cover available.")

    case .readlist:
      guard
        let readList = try await database.fetchReadListDisplayItem(
          readListId: id, instanceId: instanceId)
      else { throw AppErrorType.resourceNotFound(message: "Read list not found.") }
      for bookId in readList.bookIds {
        if let data = try? await bookCoverData(bookId: bookId, database: database) {
          return data
        }
      }
      throw AppErrorType.resourceNotFound(message: "No local cover available.")

    case .smartList:
      throw AppErrorType.resourceNotFound(message: "No local cover available.")
    }
  }

  @concurrent
  private static func bookCoverData(
    bookId: String,
    database: DatabaseOperator
  ) async throws -> Data {
    let instanceId = LocalInstance.instanceId
    guard
      let record = try await database.read({ db in
        try KomgaBook.fetchOne(
          db, key: CompositeID.generate(instanceId: instanceId, id: bookId))
      })
    else {
      throw AppErrorType.resourceNotFound(message: "Book not found.")
    }

    if record.mediaProfile == MediaProfile.pdf.rawValue,
      let pdfURL = await BookContentStore.shared.pdfURL(instanceId: instanceId, bookId: bookId),
      let pdfData = await renderPDFPage(at: pdfURL, pageIndex: 0)
    {
      return pdfData
    }

    if record.mediaProfile == MediaProfile.epub.rawValue,
      let source = await BookContentStore.shared.resolveSource(instanceId: instanceId, bookId: bookId),
      let epubURL = source.localOriginalFileURL,
      let coverData = try? await extractEpubCover(epubURL: epubURL, record: record)
    {
      return coverData
    }

    guard let firstPage = record.pages?.first else {
      throw AppErrorType.noRenderablePages
    }
    guard
      let url = try await BookContentStore.shared.pageImageURL(
        instanceId: instanceId, bookId: bookId, page: firstPage)
    else {
      throw AppErrorType.fileNotFound(path: firstPage.fileName)
    }
    return try downsampleJPEG(at: url)
  }

  @concurrent
  private static func pageThumbnailData(
    bookId: String,
    page: Int,
    database: DatabaseOperator
  ) async throws -> Data {
    let instanceId = LocalInstance.instanceId
    let record = try await database.read { db in
      try KomgaBook.fetchOne(
        db, key: CompositeID.generate(instanceId: instanceId, id: bookId))
    }
    // Page previews share the global PDF render slot with the reader so
    // jump-sheet scrubbing cannot rasterize alongside visible page renders.
    if record?.mediaProfile == MediaProfile.pdf.rawValue,
      let pdfURL = await BookContentStore.shared.pdfURL(instanceId: instanceId, bookId: bookId),
      let data = try await DivinaPdfRenderService.shared.thumbnailPNGData(
        instanceId: instanceId,
        bookId: bookId,
        documentURL: pdfURL,
        pageNumber: page,
        maxDimension: maxCoverDimension
      )
    {
      return data
    }

    guard
      let url = try await BookContentStore.shared.pageImageURL(
        instanceId: instanceId, bookId: bookId, pageNumber: page, fileExtension: "jpg")
    else {
      throw AppErrorType.fileNotFound(path: "page-\(page)")
    }
    return try downsampleJPEG(at: url)
  }

  private static func renderPDFPage(at url: URL, pageIndex: Int) async -> Data? {
    guard
      let image = await PDFDocumentCache.shared.pageImage(
        at: url, pageIndex: pageIndex, maxDimension: maxCoverDimension)
    else { return nil }
    return encodeJPEG(image)
  }

  fileprivate static func renderPageImage(_ page: PDFPage, maxDimension: CGFloat) -> CGImage? {
    let bounds = LocalMetadataExtractor.pdfPageSize(page)
    guard bounds.width > 0, bounds.height > 0 else { return nil }

    let scale = min(maxDimension / bounds.width, maxDimension / bounds.height)
    let width = Int(max(1, (bounds.width * scale).rounded()))
    let height = Int(max(1, (bounds.height * scale).rounded()))

    guard
      let context = CGContext(
        data: nil,
        width: width,
        height: height,
        bitsPerComponent: 8,
        bytesPerRow: 0,
        space: CGColorSpaceCreateDeviceRGB(),
        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
      )
    else { return nil }

    context.interpolationQuality = .high
    context.setShouldAntialias(true)
    context.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: 1))
    context.fill(CGRect(x: 0, y: 0, width: width, height: height))
    context.saveGState()
    context.scaleBy(
      x: CGFloat(width) / bounds.width,
      y: CGFloat(height) / bounds.height
    )
    page.draw(with: .mediaBox, to: context)
    context.restoreGState()
    return context.makeImage()
  }

  private static func extractEpubCover(epubURL: URL, record: KomgaBook) async throws -> Data? {
    let attributes = try? FileManager.default.attributesOfItem(atPath: epubURL.path)
    let missKey: String? = attributes.map {
      "\(epubURL.path)|\(($0[.size] as? NSNumber)?.int64Value ?? 0)|"
        + "\(($0[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0)|"
        + "\(($0[.systemFileNumber] as? NSNumber)?.int64Value ?? 0)"
    }
    if let missKey, await EpubCoverMissCache.shared.contains(missKey) {
      return nil
    }

    let manifest = record.webPubManifestRaw.flatMap {
      RawCodableStore.decode(WebPubPublication.self, from: $0)
    }
    let images = manifest?.images ?? []
    // Comic EPUBs without a declared cover fall back to spine page 1 below,
    // matching Komga's poster fallback rather than an arbitrary manifest image.
    let fallbackImage = (record.media?.epubDivinaCompatible ?? false) ? nil : images.first
    let coverLink = images.first(where: { $0.rel == "cover" }) ?? fallbackImage
    var coverHref = coverLink?.href

    if coverHref == nil {
      // Only a successful parse with no cover entry counts as a cover miss;
      // transient read/coordination failures must not hide the cover.
      guard
        let parsed = try? await LocalEpubParser.parse(
          fileURL: epubURL, fallbackTitle: record.name)
      else { return nil }
      coverHref = parsed.metadata.coverArchiveEntry
    }

    guard let href = coverHref,
      let entryPath = BookStorageLayout.manifestResourcePath(from: href)
    else {
      if let missKey { await EpubCoverMissCache.shared.insert(missKey) }
      return nil
    }

    let entries = try ArchiveExtractionService.regularArchivePaths(
      in: epubURL,
      normalizePath: BookStorageLayout.normalizeArchivePath
    )
    guard let original = entries[entryPath] ?? entries[entryPath.lowercased()] else {
      if let missKey { await EpubCoverMissCache.shared.insert(missKey) }
      return nil
    }
    let data = try ArchiveExtractionService.fileData(from: epubURL, entryPath: original)
    return try downsampleJPEG(data: data)
  }

  private static func downsampleJPEG(data: Data) throws -> Data {
    let options = [kCGImageSourceShouldCache: false] as CFDictionary
    guard let source = CGImageSourceCreateWithData(data as CFData, options) else {
      throw AppErrorType.dataCorrupted(message: "Unreadable EPUB cover image.")
    }
    return try downsampleJPEG(source: source)
  }

  private static func downsampleJPEG(at url: URL) throws -> Data {
    let options = [kCGImageSourceShouldCache: false] as CFDictionary
    guard let source = CGImageSourceCreateWithURL(url as CFURL, options) else {
      throw AppErrorType.dataCorrupted(message: "Unreadable cover image.")
    }
    return try downsampleJPEG(source: source)
  }

  private static func downsampleJPEG(source: CGImageSource) throws -> Data {

    let thumbnailOptions =
      [
        kCGImageSourceCreateThumbnailFromImageAlways: true,
        kCGImageSourceShouldCacheImmediately: true,
        kCGImageSourceCreateThumbnailWithTransform: true,
        kCGImageSourceThumbnailMaxPixelSize: maxCoverDimension,
      ] as CFDictionary

    guard
      let image = CGImageSourceCreateThumbnailAtIndex(source, 0, thumbnailOptions)
    else {
      throw AppErrorType.dataCorrupted(message: "Unable to decode cover image.")
    }

    guard let data = encodeJPEG(image) else {
      throw AppErrorType.unknown(message: "Unable to encode cover image.")
    }
    return data
  }

  private static func encodeJPEG(_ image: CGImage) -> Data? {
    let data = NSMutableData()
    guard
      let destination = CGImageDestinationCreateWithData(
        data, UTType.jpeg.identifier as CFString, 1, nil)
    else { return nil }
    CGImageDestinationAddImage(
      destination, image, [kCGImageDestinationLossyCompressionQuality: 0.85] as CFDictionary)
    guard CGImageDestinationFinalize(destination) else { return nil }
    return data as Data
  }
}
