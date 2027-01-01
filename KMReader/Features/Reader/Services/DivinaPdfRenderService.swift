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

/// Sole owner of rendered page images for local PDFs in the DIVINA reader.
/// Pages render strictly on demand through one global rasterization slot
/// (visible pages ahead of lookahead), each in its own `autoreleasepool` with a
/// short-lived `PDFDocument`. Rendered files are staged and published only
/// while the book's render generation (quality + source stamp) is still
/// current, so a quality or source change can never publish stale pages.
actor DivinaPdfRenderService {
  enum Priority: Comparable, Sendable {
    case visible
    case lookahead
  }

  struct MetadataResult: Sendable {
    let pages: [BookPage]
    let tableOfContents: [ReaderTOCEntry]
  }

  struct PreparationOutcome: Sendable {
    /// Render quality or source changed (or no stamp existed yet), so stored
    /// page pixel dimensions may not match what will be rendered.
    let didInvalidateRenders: Bool
    /// The underlying PDF file changed, so the table of contents is stale too.
    let didChangeSource: Bool
  }

  private struct BookKey: Hashable, Sendable {
    let instanceId: String
    let bookId: String
  }

  private struct PageKey: Hashable, Sendable {
    let instanceId: String
    let bookId: String
    let pageNumber: Int

    var bookKey: BookKey {
      BookKey(instanceId: instanceId, bookId: bookId)
    }
  }

  private struct BookGeneration: Sendable {
    let stamp: String
    let renderQuality: PdfOfflineRenderQuality
    let sourceStamp: String?
    let didInvalidateRenders: Bool
    let didChangeSource: Bool
  }

  private struct RenderEntry {
    let id: UUID
    let generationStamp: String
    var waiterCount: Int
    var priority: Priority
    let task: Task<URL?, Never>
  }

  private struct SlotWaiter {
    let id: UUID
    let pageKey: PageKey?
    var priority: Priority
    let continuation: CheckedContinuation<Void, any Error>
  }

  static let shared = DivinaPdfRenderService()

  private let logger = AppLogger(.reader)
  private var generations: [BookKey: BookGeneration] = [:]
  private var validationTasks: [BookKey: Task<BookGeneration, Never>] = [:]
  private var inFlightRenders: [PageKey: RenderEntry] = [:]
  private var storageDirtyBooks: Set<BookKey> = []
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

  /// Validates the book's render generation against the current render quality
  /// and source file, sweeping stale renders. Forces a source-file check so a
  /// replaced local file is noticed on every book open.
  func prepareForReading(
    instanceId: String,
    bookId: String,
    documentURL: URL
  ) async -> PreparationOutcome {
    let generation = await resolveGeneration(
      bookKey: BookKey(instanceId: instanceId, bookId: bookId),
      documentURL: documentURL,
      forceSourceCheck: true
    )
    return PreparationOutcome(
      didInvalidateRenders: generation.didInvalidateRenders,
      didChangeSource: generation.didChangeSource
    )
  }

  /// Clears the stored render stamp so the next open revalidates and retries
  /// metadata extraction after a failure.
  func invalidateRenderStamp(instanceId: String, bookId: String) async {
    let bookKey = BookKey(instanceId: instanceId, bookId: bookId)
    generations.removeValue(forKey: bookKey)
    await BookContentStore.shared.clearPDFRenderStamp(instanceId: instanceId, bookId: bookId)
  }

  /// Promotes a queued render to visible priority when the reader lands on a
  /// page that lookahead already started.
  func prioritizeVisiblePage(instanceId: String, bookId: String, pageNumber: Int) {
    let pageKey = PageKey(instanceId: instanceId, bookId: bookId, pageNumber: pageNumber)
    inFlightRenders[pageKey]?.priority = .visible
    for index in slotWaiters.indices where slotWaiters[index].pageKey == pageKey {
      slotWaiters[index].priority = .visible
    }
  }

  /// Returns book IDs whose rendered PDF files changed since the last drain, so
  /// callers can coalesce downloaded-size reconciliation.
  func consumeStorageDirtyBookIDs(instanceId: String) -> [String] {
    let matching = storageDirtyBooks.filter { $0.instanceId == instanceId }
    storageDirtyBooks.subtract(matching)
    return matching.map(\.bookId)
  }

  func renderedPageURL(
    instanceId: String,
    bookId: String,
    documentURL: URL,
    pageNumber: Int,
    priority: Priority
  ) async -> URL? {
    guard pageNumber > 0 else { return nil }

    let bookKey = BookKey(instanceId: instanceId, bookId: bookId)
    let generation = await resolveGeneration(
      bookKey: bookKey,
      documentURL: documentURL,
      forceSourceCheck: false
    )

    let pageKey = PageKey(instanceId: instanceId, bookId: bookId, pageNumber: pageNumber)
    let bookDir = BookStorageLayout.bookDirectoryURL(instanceId: instanceId, bookId: bookId)
    let outputURL = BookStorageLayout.renderedPageFileURL(bookDir: bookDir, pageNumber: pageNumber)
    if FileManager.default.fileExists(atPath: outputURL.path) {
      return outputURL
    }

    let entry: RenderEntry
    if var existing = inFlightRenders[pageKey], existing.generationStamp == generation.stamp {
      existing.waiterCount += 1
      if priority == .visible {
        existing.priority = .visible
        for index in slotWaiters.indices where slotWaiters[index].pageKey == pageKey {
          slotWaiters[index].priority = .visible
        }
      }
      inFlightRenders[pageKey] = existing
      entry = existing
    } else {
      let entryID = UUID()
      let task = Task<URL?, Never> {
        let result = await self.performRender(
          pageKey: pageKey,
          documentURL: documentURL,
          generation: generation,
          priority: priority
        )
        self.finishRender(for: pageKey, entryID: entryID)
        return result
      }
      entry = RenderEntry(
        id: entryID,
        generationStamp: generation.stamp,
        waiterCount: 1,
        priority: priority,
        task: task
      )
      inFlightRenders[pageKey] = entry
    }

    return await withTaskCancellationHandler {
      await entry.task.value
    } onCancel: {
      Task { await self.releaseWaiter(for: pageKey, entryID: entry.id) }
    }
  }

  /// Renders a small thumbnail straight from the PDF through the shared render
  /// slot, without producing a full-resolution page file.
  func thumbnailPNGData(
    instanceId: String,
    bookId: String,
    documentURL: URL,
    pageNumber: Int,
    maxDimension: CGFloat
  ) async -> Data? {
    guard pageNumber > 0 else { return nil }
    let slotID = UUID()
    do {
      try await acquireRenderSlot(id: slotID, pageKey: nil, priority: .lookahead)
    } catch {
      return nil
    }
    defer { releaseRenderSlot() }

    guard !Task.isCancelled else { return nil }
    guard
      await BookContentStore.shared.isLocallyReadable(instanceId: instanceId, bookId: bookId)
    else { return nil }
    guard !Task.isCancelled else { return nil }

    let renderTask = Task.detached(priority: .utility) {
      Self.renderThumbnailPNGData(
        documentURL: documentURL,
        pageNumber: pageNumber,
        maxDimension: maxDimension
      )
    }
    return await withTaskCancellationHandler {
      await renderTask.value
    } onCancel: {
      renderTask.cancel()
    }
  }

  // MARK: - Render Generation

  private func resolveGeneration(
    bookKey: BookKey,
    documentURL: URL,
    forceSourceCheck: Bool
  ) async -> BookGeneration {
    let renderQuality = AppConfig.pdfOfflineRenderQuality
    if !forceSourceCheck,
      let cached = generations[bookKey],
      cached.renderQuality == renderQuality
    {
      return cached
    }

    if let existingTask = validationTasks[bookKey] {
      let generation = await existingTask.value
      if !forceSourceCheck, generation.renderQuality == renderQuality {
        return generation
      }
    }

    let task = Task<BookGeneration, Never> {
      await self.computeGeneration(
        bookKey: bookKey,
        documentURL: documentURL,
        renderQuality: renderQuality
      )
    }
    validationTasks[bookKey] = task
    let generation = await task.value
    validationTasks.removeValue(forKey: bookKey)
    applyGeneration(generation, for: bookKey)
    return generation
  }

  private func computeGeneration(
    bookKey: BookKey,
    documentURL: URL,
    renderQuality: PdfOfflineRenderQuality
  ) async -> BookGeneration {
    let sourceStamp = BookStorageLayout.sourceModificationStamp(for: documentURL)
    let expectedStamp = BookStorageLayout.pdfRenderStamp(
      renderQuality: renderQuality,
      sourceStamp: sourceStamp
    )
    let storedStamp = await BookContentStore.shared.readPDFRenderStamp(
      instanceId: bookKey.instanceId,
      bookId: bookKey.bookId
    )
    if storedStamp == expectedStamp {
      return BookGeneration(
        stamp: expectedStamp,
        renderQuality: renderQuality,
        sourceStamp: sourceStamp,
        didInvalidateRenders: false,
        didChangeSource: false
      )
    }

    let previousSourceStamp = generations[bookKey]?.sourceStamp
    let bookDir = BookStorageLayout.bookDirectoryURL(
      instanceId: bookKey.instanceId, bookId: bookKey.bookId)
    let removedCount = BookStorageLayout.clearRenderedPDFPages(bookDir: bookDir)
    await BookContentStore.shared.writePDFRenderStamp(
      instanceId: bookKey.instanceId,
      bookId: bookKey.bookId,
      stamp: expectedStamp
    )
    if removedCount > 0 {
      storageDirtyBooks.insert(bookKey)
      logger.debug(
        "🧹 Cleared \(removedCount) stale offline PDF page(s) for book \(bookKey.bookId)")
    }
    let didChangeSource = previousSourceStamp != nil && previousSourceStamp != sourceStamp
    return BookGeneration(
      stamp: expectedStamp,
      renderQuality: renderQuality,
      sourceStamp: sourceStamp,
      didInvalidateRenders: true,
      didChangeSource: didChangeSource
    )
  }

  private func applyGeneration(_ generation: BookGeneration, for bookKey: BookKey) {
    generations[bookKey] = generation
    let superseded = inFlightRenders.filter {
      $0.key.bookKey == bookKey && $0.value.generationStamp != generation.stamp
    }
    for (pageKey, entry) in superseded {
      entry.task.cancel()
      inFlightRenders.removeValue(forKey: pageKey)
    }
  }

  // MARK: - Rendering

  private func releaseWaiter(for pageKey: PageKey, entryID: UUID) {
    guard var entry = inFlightRenders[pageKey], entry.id == entryID else { return }
    entry.waiterCount -= 1
    if entry.waiterCount > 0 {
      inFlightRenders[pageKey] = entry
      return
    }
    entry.task.cancel()
    inFlightRenders.removeValue(forKey: pageKey)
  }

  private func finishRender(for pageKey: PageKey, entryID: UUID) {
    guard inFlightRenders[pageKey]?.id == entryID else { return }
    inFlightRenders.removeValue(forKey: pageKey)
  }

  private func performRender(
    pageKey: PageKey,
    documentURL: URL,
    generation: BookGeneration,
    priority: Priority
  ) async -> URL? {
    let slotID = UUID()
    do {
      try await acquireRenderSlot(id: slotID, pageKey: pageKey, priority: priority)
    } catch {
      return nil
    }
    defer { releaseRenderSlot() }

    guard !Task.isCancelled, generations[pageKey.bookKey]?.stamp == generation.stamp else {
      return nil
    }
    guard
      await BookContentStore.shared.isLocallyReadable(
        instanceId: pageKey.instanceId,
        bookId: pageKey.bookId
      )
    else { return nil }
    guard !Task.isCancelled, generations[pageKey.bookKey]?.stamp == generation.stamp else {
      return nil
    }

    let bookDir = BookStorageLayout.bookDirectoryURL(
      instanceId: pageKey.instanceId, bookId: pageKey.bookId)
    let stagingURL = BookStorageLayout.renderedPDFStagingURL(bookDir: bookDir)
    let renderQuality = generation.renderQuality
    let pageNumber = pageKey.pageNumber

    let renderTask = Task.detached(priority: .userInitiated) {
      Self.renderPNGToStaging(
        documentURL: documentURL,
        pageNumber: pageNumber,
        renderQuality: renderQuality,
        bookDir: bookDir,
        stagingURL: stagingURL
      )
    }
    let staged = await withTaskCancellationHandler {
      await renderTask.value
    } onCancel: {
      renderTask.cancel()
    }
    defer { try? FileManager.default.removeItem(at: stagingURL) }

    guard staged, !Task.isCancelled,
      generations[pageKey.bookKey]?.stamp == generation.stamp
    else { return nil }

    let outputURL = BookStorageLayout.renderedPageFileURL(bookDir: bookDir, pageNumber: pageNumber)
    do {
      if FileManager.default.fileExists(atPath: outputURL.path) {
        _ = try FileManager.default.replaceItemAt(outputURL, withItemAt: stagingURL)
      } else {
        try FileManager.default.moveItem(at: stagingURL, to: outputURL)
      }
    } catch {
      logger.error("❌ Failed to publish rendered PDF page \(outputURL.lastPathComponent): \(error)")
      return nil
    }

    BookStorageLayout.excludeFromBackupIfNeeded(at: outputURL)
    storageDirtyBooks.insert(pageKey.bookKey)
    return outputURL
  }

  private func acquireRenderSlot(
    id: UUID,
    pageKey: PageKey?,
    priority: Priority
  ) async throws {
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
          slotWaiters.append(
            SlotWaiter(id: id, pageKey: pageKey, priority: priority, continuation: continuation)
          )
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
      let left = slotWaiters[lhs]
      let right = slotWaiters[rhs]
      if left.priority != right.priority {
        return left.priority < right.priority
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
                targetPixelSize(for: $0, maxLongEdge: renderQuality.maxLongEdge)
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

    nonisolated private static func renderPNGToStaging(
      documentURL: URL,
      pageNumber: Int,
      renderQuality: PdfOfflineRenderQuality,
      bookDir: URL,
      stagingURL: URL
    ) -> Bool {
      autoreleasepool {
        guard !Task.isCancelled else { return false }
        guard let document = PDFDocument(url: documentURL),
          let page = document.page(at: pageNumber - 1),
          let cgImage = renderPageImage(page: page, maxLongEdge: renderQuality.maxLongEdge),
          !Task.isCancelled
        else {
          return false
        }

        BookStorageLayout.ensureDirectoryExists(at: bookDir)
        guard
          let destination = CGImageDestinationCreateWithURL(
            stagingURL as CFURL,
            UTType.png.identifier as CFString,
            1,
            nil
          )
        else {
          return false
        }
        CGImageDestinationAddImage(destination, cgImage, nil)
        return CGImageDestinationFinalize(destination)
      }
    }

    nonisolated private static func renderThumbnailPNGData(
      documentURL: URL,
      pageNumber: Int,
      maxDimension: CGFloat
    ) -> Data? {
      autoreleasepool {
        guard !Task.isCancelled else { return nil }
        guard let document = PDFDocument(url: documentURL),
          let page = document.page(at: pageNumber - 1),
          let cgImage = renderPageImage(page: page, maxLongEdge: maxDimension),
          !Task.isCancelled
        else {
          return nil
        }

        let data = NSMutableData()
        guard
          let destination = CGImageDestinationCreateWithData(
            data,
            UTType.png.identifier as CFString,
            1,
            nil
          )
        else {
          return nil
        }
        CGImageDestinationAddImage(destination, cgImage, nil)
        guard CGImageDestinationFinalize(destination) else { return nil }
        return data as Data
      }
    }

    nonisolated private static func renderPageImage(
      page: PDFPage,
      maxLongEdge: CGFloat
    ) -> CGImage? {
      let pageBounds = page.bounds(for: .mediaBox).standardized
      guard let targetPixelSize = targetPixelSize(for: page, maxLongEdge: maxLongEdge) else {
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

    nonisolated private static func targetPixelSize(
      for page: PDFPage,
      maxLongEdge: CGFloat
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
      let renderScale = min(4.0, maxLongEdge / maxDimension)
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

    nonisolated private static func renderPNGToStaging(
      documentURL _: URL,
      pageNumber _: Int,
      renderQuality _: PdfOfflineRenderQuality,
      bookDir _: URL,
      stagingURL _: URL
    ) -> Bool {
      false
    }

    nonisolated private static func renderThumbnailPNGData(
      documentURL _: URL,
      pageNumber _: Int,
      maxDimension _: CGFloat
    ) -> Data? {
      nil
    }
  #endif
}
