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

    case .collection, .readlist, .smartList:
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
      let pdfData = renderPDFPage(at: pdfURL, pageIndex: 0)
    {
      return pdfData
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
    if record?.mediaProfile == MediaProfile.pdf.rawValue,
      let pdfURL = await BookContentStore.shared.pdfURL(instanceId: instanceId, bookId: bookId),
      let data = renderPDFPage(at: pdfURL, pageIndex: page - 1)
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

  private static func renderPDFPage(at url: URL, pageIndex: Int) -> Data? {
    guard let document = PDFDocument(url: url),
      pageIndex >= 0, pageIndex < document.pageCount,
      let page = document.page(at: pageIndex)
    else { return nil }

    let bounds = LocalMetadataExtractor.pdfPageSize(page)
    guard bounds.width > 0, bounds.height > 0 else { return nil }
    let scale = min(maxCoverDimension / bounds.width, maxCoverDimension / bounds.height)
    let size = CGSize(
      width: max(1, (bounds.width * scale).rounded()),
      height: max(1, (bounds.height * scale).rounded())
    )
    let image = page.thumbnail(of: size, for: .mediaBox)
    return PlatformHelper.jpegData(from: image)
  }

  private static func downsampleJPEG(at url: URL) throws -> Data {
    let options = [kCGImageSourceShouldCache: false] as CFDictionary
    guard let source = CGImageSourceCreateWithURL(url as CFURL, options) else {
      throw AppErrorType.dataCorrupted(message: "Unreadable cover image.")
    }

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

    let data = NSMutableData()
    guard
      let destination = CGImageDestinationCreateWithData(
        data, UTType.jpeg.identifier as CFString, 1, nil)
    else {
      throw AppErrorType.unknown(message: "Unable to encode cover image.")
    }
    CGImageDestinationAddImage(
      destination, image, [kCGImageDestinationLossyCompressionQuality: 0.85] as CFDictionary)
    guard CGImageDestinationFinalize(destination) else {
      throw AppErrorType.unknown(message: "Unable to finalize cover image.")
    }
    return data as Data
  }
}
