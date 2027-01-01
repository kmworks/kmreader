//
// PanelPageImageLoader.swift
//
//

import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

actor PanelPageImageLoader {
  private let imageCache = ImageCache()

  func pageImage(
    bookId: String,
    page: BookPage,
    priority: DivinaPdfRenderService.Priority
  ) async -> CGImage? {
    guard let fileURL = await resolvedFileURL(bookId: bookId, page: page, priority: priority),
      !Task.isCancelled
    else { return nil }
    return await Self.decodeCGImage(at: fileURL)
  }

  // MARK: - Private

  private func resolvedFileURL(
    bookId: String,
    page: BookPage,
    priority: DivinaPdfRenderService.Priority
  ) async -> URL? {
    // 1. Offline downloaded or local content; local PDFs render on demand
    //    through the shared renderer so detection joins the reader's render.
    let instanceId = AppConfig.current.instanceId
    switch try? await BookContentStore.shared.localPageContent(
      instanceId: instanceId,
      bookId: bookId,
      page: page
    ) {
    case .image(let offlineURL):
      return offlineURL
    case .pdf(let documentURL):
      if let renderedURL = await DivinaPdfRenderService.shared.renderedPageURL(
        instanceId: instanceId,
        bookId: bookId,
        documentURL: documentURL,
        pageNumber: page.number,
        priority: priority
      ) {
        return renderedURL
      }
    case nil:
      break
    }

    guard !Task.isCancelled else { return nil }

    // 2. Disk cache hit (shares namespace with reader's own ImageCache)
    if await imageCache.hasImage(bookId: bookId, page: page) {
      return imageCache.imageFileURL(bookId: bookId, page: page)
    }

    // 3. Network fetch – skipped when offline or page streaming is not granted
    guard !Task.isCancelled, !AppConfig.isOffline, AppConfig.capabilities.canStreamPages else {
      return nil
    }
    guard let remoteURL = await resolvedDownloadURL(for: page, bookId: bookId) else { return nil }

    do {
      let result = try await BookService.downloadImageResource(at: remoteURL)
      await imageCache.storeImageData(result.data, bookId: bookId, page: page)
      guard await imageCache.hasImage(bookId: bookId, page: page) else { return nil }
      return imageCache.imageFileURL(bookId: bookId, page: page)
    } catch {
      return nil
    }
  }

  private func resolvedDownloadURL(for page: BookPage, bookId: String) async -> URL? {
    if let url = page.downloadURL { return url }
    return BookService.getBookPageURL(bookId: bookId, page: page.number)
  }

  // Runs detached so the CGImageSource decode never blocks the main thread or the actor.
  private static func decodeCGImage(at fileURL: URL) async -> CGImage? {
    await Task.detached(priority: Task.currentPriority) {
      guard let source = CGImageSourceCreateWithURL(fileURL as CFURL, nil) else { return nil }
      return CGImageSourceCreateImageAtIndex(source, 0, nil)
    }.value
  }
}
