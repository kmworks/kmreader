//
// DivinaPdfRenderService.swift
//
//

import Foundation
import ImageIO
import UniformTypeIdentifiers

#if os(iOS) || os(macOS)
  import PDFKit
#endif

/// Renders local PDF pages on demand for the DIVINA reader. Rasterization is
/// serialized through one global slot (visible pages ahead of lookahead), each
/// page runs in its own `autoreleasepool` with a short-lived `PDFDocument`, and
/// pages are never pre-rendered for the whole book.
actor DivinaPdfRenderService {
  enum Priority: Comparable, Sendable {
    case visible
    case lookahead
  }

  struct MetadataResult: Sendable {
    let pages: [BookPage]
    let tableOfContents: [ReaderTOCEntry]
  }

  private struct BookKey: Hashable, Sendable {
    let instanceId: String
    let bookId: String
  }

  private struct RenderKey: Hashable, Sendable {
    let instanceId: String
    let bookId: String
    let pageNumber: Int
  }

  private struct RenderEntry {
    let id: UUID
    var waiterCount: Int
    var priority: Priority
    let task: Task<URL?, Never>
  }

  private struct SlotWaiter {
    let id: UUID
    let key: RenderKey
    let continuation: CheckedContinuation<Void, any Error>
  }

  static let shared = DivinaPdfRenderService()

  private let logger = AppLogger(.reader)
  private var validatedRenderQualities: [BookKey: PdfOfflineRenderQuality] = [:]
  private var inFlightRenders: [RenderKey: RenderEntry] = [:]
  private var isRenderSlotHeld = false
  private var slotWaiters: [SlotWaiter] = []
  private var activeSlotWaiterIDs: Set<UUID> = []
  private var cancelledSlotWaiterIDs: Set<UUID> = []

  private init() {}

  func loadMetadata(documentURL: URL) async -> MetadataResult? {
    let renderQuality = AppConfig.pdfOfflineRenderQuality
    return await Self.loadDocumentMetadata(
      documentURL: documentURL,
      renderQuality: renderQuality
    )
  }

  /// Ensures cached page renders in the book's derived directory match the
  /// current render quality and source file, sweeping stale ones. Called once
  /// per book open so a replaced source file is noticed. Returns true when
  /// stale renders were removed so callers can refresh stored page sizes.
  @discardableResult
  func prepareForReading(
    instanceId: String,
    bookId: String,
    documentURL: URL
  ) async -> Bool {
    await validateRenderStamp(
      bookKey: BookKey(instanceId: instanceId, bookId: bookId),
      documentURL: documentURL,
      forceSourceCheck: true
    )
  }

  private func validateRenderStamp(
    bookKey: BookKey,
    documentURL: URL,
    forceSourceCheck: Bool
  ) async -> Bool {
    let renderQuality = AppConfig.pdfOfflineRenderQuality
    if !forceSourceCheck, validatedRenderQualities[bookKey] == renderQuality {
      return false
    }

    let expectedStamp = BookStorageLayout.pdfRenderStamp(
      renderQuality: renderQuality,
      sourceStamp: BookStorageLayout.sourceModificationStamp(for: documentURL)
    )
    let storedStamp = await BookContentStore.shared.readPDFRenderStamp(
      instanceId: bookKey.instanceId,
      bookId: bookKey.bookId
    )
    guard storedStamp != expectedStamp else {
      validatedRenderQualities[bookKey] = renderQuality
      return false
    }

    let bookDir = BookStorageLayout.bookDirectoryURL(
      instanceId: bookKey.instanceId, bookId: bookKey.bookId)
    let removedCount = BookStorageLayout.clearRenderedPDFPages(bookDir: bookDir)
    await BookContentStore.shared.writePDFRenderStamp(
      instanceId: bookKey.instanceId,
      bookId: bookKey.bookId,
      stamp: expectedStamp
    )
    validatedRenderQualities[bookKey] = renderQuality
    if removedCount > 0 {
      logger.debug(
        "🧹 Cleared \(removedCount) stale offline PDF page(s) for book \(bookKey.bookId)")
    }
    return removedCount > 0
  }

  /// Promotes a queued render to visible priority when the reader lands on a
  /// page that lookahead already started.
  func prioritizeVisiblePage(instanceId: String, bookId: String, pageNumber: Int) {
    let key = RenderKey(instanceId: instanceId, bookId: bookId, pageNumber: pageNumber)
    inFlightRenders[key]?.priority = .visible
  }

  func renderedPageURL(
    instanceId: String,
    bookId: String,
    documentURL: URL,
    pageNumber: Int,
    priority: Priority
  ) async -> URL? {
    guard pageNumber > 0 else { return nil }

    _ = await validateRenderStamp(
      bookKey: BookKey(instanceId: instanceId, bookId: bookId),
      documentURL: documentURL,
      forceSourceCheck: false
    )

    let key = RenderKey(instanceId: instanceId, bookId: bookId, pageNumber: pageNumber)
    let bookDir = BookStorageLayout.bookDirectoryURL(instanceId: instanceId, bookId: bookId)
    let outputURL = BookStorageLayout.renderedPageFileURL(bookDir: bookDir, pageNumber: pageNumber)
    if FileManager.default.fileExists(atPath: outputURL.path) {
      return outputURL
    }

    let entry: RenderEntry
    if var existing = inFlightRenders[key] {
      existing.waiterCount += 1
      if priority == .visible {
        existing.priority = .visible
      }
      inFlightRenders[key] = existing
      entry = existing
    } else {
      let renderQuality = AppConfig.pdfOfflineRenderQuality
      let entryID = UUID()
      let task = Task<URL?, Never> {
        let result = await self.performRender(
          key: key,
          documentURL: documentURL,
          renderQuality: renderQuality
        )
        self.finishRender(for: key, entryID: entryID)
        return result
      }
      entry = RenderEntry(id: entryID, waiterCount: 1, priority: priority, task: task)
      inFlightRenders[key] = entry
    }

    return await withTaskCancellationHandler {
      await entry.task.value
    } onCancel: {
      Task { await self.releaseWaiter(for: key, entryID: entry.id) }
    }
  }

  private func releaseWaiter(for key: RenderKey, entryID: UUID) {
    guard var entry = inFlightRenders[key], entry.id == entryID else { return }
    entry.waiterCount -= 1
    if entry.waiterCount > 0 {
      inFlightRenders[key] = entry
      return
    }
    entry.task.cancel()
    inFlightRenders.removeValue(forKey: key)
  }

  private func finishRender(for key: RenderKey, entryID: UUID) {
    guard inFlightRenders[key]?.id == entryID else { return }
    inFlightRenders.removeValue(forKey: key)
  }

  private func performRender(
    key: RenderKey,
    documentURL: URL,
    renderQuality: PdfOfflineRenderQuality
  ) async -> URL? {
    let slotID = UUID()
    do {
      try await acquireRenderSlot(id: slotID, key: key)
    } catch {
      return nil
    }
    defer { releaseRenderSlot() }

    guard !Task.isCancelled else { return nil }
    guard
      await BookContentStore.shared.isLocallyReadable(
        instanceId: key.instanceId,
        bookId: key.bookId
      )
    else { return nil }
    guard !Task.isCancelled else { return nil }

    let renderTask = Task.detached(priority: .userInitiated) {
      Self.renderSinglePage(
        instanceId: key.instanceId,
        bookId: key.bookId,
        documentURL: documentURL,
        pageNumber: key.pageNumber,
        renderQuality: renderQuality
      )
    }
    return await withTaskCancellationHandler {
      await renderTask.value
    } onCancel: {
      renderTask.cancel()
    }
  }

  private func acquireRenderSlot(id: UUID, key: RenderKey) async throws {
    if !isRenderSlotHeld {
      isRenderSlotHeld = true
      return
    }

    activeSlotWaiterIDs.insert(id)
    defer {
      activeSlotWaiterIDs.remove(id)
      cancelledSlotWaiterIDs.remove(id)
    }

    try await withTaskCancellationHandler {
      try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
        if cancelledSlotWaiterIDs.remove(id) != nil {
          continuation.resume(throwing: CancellationError())
        } else {
          slotWaiters.append(SlotWaiter(id: id, key: key, continuation: continuation))
        }
      }
    } onCancel: {
      Task { await self.cancelSlotWaiter(id: id) }
    }
  }

  private func cancelSlotWaiter(id: UUID) {
    guard activeSlotWaiterIDs.contains(id) else { return }
    if let index = slotWaiters.firstIndex(where: { $0.id == id }) {
      let waiter = slotWaiters.remove(at: index)
      activeSlotWaiterIDs.remove(id)
      waiter.continuation.resume(throwing: CancellationError())
    } else {
      cancelledSlotWaiterIDs.insert(id)
    }
  }

  private func releaseRenderSlot() {
    let nextIndex = slotWaiters.indices.min { lhs, rhs in
      let leftPriority = inFlightRenders[slotWaiters[lhs].key]?.priority ?? .lookahead
      let rightPriority = inFlightRenders[slotWaiters[rhs].key]?.priority ?? .lookahead
      if leftPriority != rightPriority {
        return leftPriority < rightPriority
      }
      return lhs < rhs
    }
    guard let nextIndex else {
      isRenderSlotHeld = false
      return
    }
    let waiter = slotWaiters.remove(at: nextIndex)
    waiter.continuation.resume()
  }

  #if os(iOS) || os(macOS)
    nonisolated private static func loadDocumentMetadata(
      documentURL: URL,
      renderQuality: PdfOfflineRenderQuality
    ) async -> MetadataResult? {
      await Task.detached(priority: .userInitiated) {
        autoreleasepool {
          guard let document = PDFDocument(url: documentURL) else {
            return nil
          }

          let totalPages = document.pageCount
          guard totalPages > 0 else {
            return MetadataResult(pages: [], tableOfContents: [])
          }

          var pages: [BookPage] = []
          pages.reserveCapacity(totalPages)

          for pageIndex in 0..<totalPages {
            let pageNumber = pageIndex + 1
            let pixelSize = autoreleasepool {
              document.page(at: pageIndex).flatMap {
                targetPixelSize(for: $0, renderQuality: renderQuality)
              }
            }
            pages.append(
              BookPage(
                number: pageNumber,
                fileName: "page-\(pageNumber).png",
                mediaType: "image/png",
                width: pixelSize.map { Int($0.width) },
                height: pixelSize.map { Int($0.height) },
                sizeBytes: nil,
                size: "",
                downloadURL: nil
              )
            )
          }

          return MetadataResult(
            pages: pages,
            tableOfContents: buildTableOfContents(from: document)
          )
        }
      }.value
    }

    nonisolated private static func renderSinglePage(
      instanceId: String,
      bookId: String,
      documentURL: URL,
      pageNumber: Int,
      renderQuality: PdfOfflineRenderQuality
    ) -> URL? {
      autoreleasepool {
        guard !Task.isCancelled else { return nil }
        let bookDir = BookStorageLayout.bookDirectoryURL(instanceId: instanceId, bookId: bookId)
        let outputURL = BookStorageLayout.renderedPageFileURL(bookDir: bookDir, pageNumber: pageNumber)
        if FileManager.default.fileExists(atPath: outputURL.path) {
          return outputURL
        }

        guard let document = PDFDocument(url: documentURL),
          let page = document.page(at: pageNumber - 1),
          let cgImage = renderPageImage(page: page, renderQuality: renderQuality),
          !Task.isCancelled
        else {
          return nil
        }

        return writePNG(cgImage: cgImage, to: outputURL, in: bookDir)
      }
    }

    nonisolated private static func renderPageImage(
      page: PDFPage,
      renderQuality: PdfOfflineRenderQuality
    ) -> CGImage? {
      let pageBounds = page.bounds(for: .mediaBox).standardized
      guard let targetPixelSize = targetPixelSize(for: page, renderQuality: renderQuality) else {
        return nil
      }

      let pixelWidth = Int(targetPixelSize.width)
      let pixelHeight = Int(targetPixelSize.height)
      let colorSpace = CGColorSpaceCreateDeviceRGB()
      let bitmapInfo = CGImageAlphaInfo.premultipliedLast.rawValue

      guard
        let context = CGContext(
          data: nil,
          width: pixelWidth,
          height: pixelHeight,
          bitsPerComponent: 8,
          bytesPerRow: 0,
          space: colorSpace,
          bitmapInfo: bitmapInfo
        )
      else {
        return nil
      }

      context.interpolationQuality = .high
      context.setShouldAntialias(true)
      context.setAllowsAntialiasing(true)
      context.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: 1))
      context.fill(CGRect(x: 0, y: 0, width: pixelWidth, height: pixelHeight))

      let scaleX = CGFloat(pixelWidth) / max(pageBounds.width, 1)
      let scaleY = CGFloat(pixelHeight) / max(pageBounds.height, 1)
      context.saveGState()
      context.scaleBy(x: scaleX, y: scaleY)
      context.translateBy(x: -pageBounds.minX, y: -pageBounds.minY)
      page.draw(with: .mediaBox, to: context)
      context.restoreGState()

      return context.makeImage()
    }

    nonisolated private static func writePNG(
      cgImage: CGImage,
      to outputURL: URL,
      in bookDir: URL
    ) -> URL? {
      BookStorageLayout.ensureDirectoryExists(at: bookDir)
      let temporaryURL = bookDir.appendingPathComponent(".\(UUID().uuidString).tmp")
      guard
        let destination = CGImageDestinationCreateWithURL(
          temporaryURL as CFURL,
          UTType.png.identifier as CFString,
          1,
          nil
        )
      else {
        return nil
      }
      CGImageDestinationAddImage(destination, cgImage, nil)
      guard CGImageDestinationFinalize(destination) else {
        try? FileManager.default.removeItem(at: temporaryURL)
        return nil
      }

      do {
        if FileManager.default.fileExists(atPath: outputURL.path) {
          _ = try FileManager.default.replaceItemAt(outputURL, withItemAt: temporaryURL)
        } else {
          try FileManager.default.moveItem(at: temporaryURL, to: outputURL)
        }
      } catch {
        try? FileManager.default.removeItem(at: temporaryURL)
        AppLogger(.offline).error(
          "❌ Failed to store rendered PDF page \(outputURL.lastPathComponent): \(error)"
        )
        return nil
      }

      BookStorageLayout.excludeFromBackupIfNeeded(at: outputURL)
      return outputURL
    }

    nonisolated private static func targetPixelSize(
      for page: PDFPage,
      renderQuality: PdfOfflineRenderQuality
    ) -> CGSize? {
      let pageBounds = page.bounds(for: .mediaBox).standardized
      let width = max(pageBounds.width, 1)
      let height = max(pageBounds.height, 1)
      let maxDimension = max(width, height)
      guard maxDimension > 0 else {
        return nil
      }

      // PDF page bounds are measured in points at 72 DPI. Rendering at up to 4x points
      // keeps text sharp on Retina screens while respecting the configured long-edge cap.
      let renderScale = min(4.0, renderQuality.maxLongEdge / maxDimension)
      return CGSize(
        width: max(1, (width * renderScale).rounded(.up)),
        height: max(1, (height * renderScale).rounded(.up))
      )
    }

    nonisolated private static func buildTableOfContents(from document: PDFDocument) -> [ReaderTOCEntry] {
      guard let outlineRoot = document.outlineRoot else { return [] }

      var entries: [ReaderTOCEntry] = []
      for index in 0..<outlineRoot.numberOfChildren {
        guard let child = outlineRoot.child(at: index),
          let entry = buildTOCEntry(from: child, in: document)
        else {
          continue
        }
        entries.append(entry)
      }
      return entries
    }

    nonisolated private static func buildTOCEntry(
      from outline: PDFOutline,
      in document: PDFDocument
    ) -> ReaderTOCEntry? {
      var childEntries: [ReaderTOCEntry] = []
      for index in 0..<outline.numberOfChildren {
        guard let child = outline.child(at: index),
          let childEntry = buildTOCEntry(from: child, in: document)
        else {
          continue
        }
        childEntries.append(childEntry)
      }

      let ownPageIndex = pageIndex(from: outline, in: document)
      let fallbackPageIndex = childEntries.first?.pageIndex
      guard let pageIndex = ownPageIndex ?? fallbackPageIndex else { return nil }

      let trimmedLabel = outline.label?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
      let title = trimmedLabel.isEmpty ? localizedPageLabel(pageIndex + 1) : trimmedLabel
      return ReaderTOCEntry(
        title: title,
        pageIndex: pageIndex,
        children: childEntries.isEmpty ? nil : childEntries
      )
    }

    nonisolated private static func pageIndex(from outline: PDFOutline, in document: PDFDocument) -> Int? {
      if let destination = outline.destination,
        let page = destination.page
      {
        let index = document.index(for: page)
        guard index != NSNotFound, index >= 0, index < document.pageCount else {
          return nil
        }
        return index
      }

      if let action = outline.action as? PDFActionGoTo,
        let page = action.destination.page
      {
        let index = document.index(for: page)
        guard index != NSNotFound, index >= 0, index < document.pageCount else {
          return nil
        }
        return index
      }

      return nil
    }

    nonisolated private static func localizedPageLabel(_ pageNumber: Int) -> String {
      let format = String(localized: "Page %d", bundle: .main, comment: "Fallback TOC title")
      return String.localizedStringWithFormat(format, pageNumber)
    }
  #else
    nonisolated private static func loadDocumentMetadata(
      documentURL _: URL,
      renderQuality _: PdfOfflineRenderQuality
    ) async -> MetadataResult? {
      nil
    }

    nonisolated private static func renderSinglePage(
      instanceId _: String,
      bookId _: String,
      documentURL _: URL,
      pageNumber _: Int,
      renderQuality _: PdfOfflineRenderQuality
    ) -> URL? {
      nil
    }
  #endif
}
