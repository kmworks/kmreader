//
// BookContentStore.swift
//
//

import Foundation

/// Resolves locally readable book content and owns read-side materialization
/// (single-page archive extraction, PDF derivatives, and EPUB WebPub preparation).
/// Download queueing and server sync remain in `OfflineManager`.
@globalActor
actor BookContentStore {
  static let shared = BookContentStore()

  private struct ArchivePathIndexCacheKey: Hashable {
    let path: String
    let fileSize: Int64
    let modificationTime: TimeInterval
    let inode: Int64
  }

  private struct WebPubPreparation {
    let id: UUID
    let task: Task<Bool, Error>
    var waiters: Int
    var cancelledWaiters: Int
  }

  private let logger = AppLogger(.offline)
  private var pageImageCachesByInstanceId: [String: ImageCache] = [:]
  private var archivePathIndexesByCacheKey: [ArchivePathIndexCacheKey: [String: String]] = [:]
  private var webPubPreparations: [String: WebPubPreparation] = [:]
  private static let archivePathIndexCacheLimit = 8
  /// Identifies staging folders created by this app launch so only folders
  /// left behind by earlier processes are swept, never a concurrent job's.
  private static let webPubSessionToken = UUID().uuidString

  private init() {}

  // MARK: - Content Location

  func resolveSource(instanceId: String, bookId: String) async -> BookContentSource? {
    if instanceId == LocalInstance.instanceId {
      guard let database = await DatabaseOperator.databaseIfConfigured(),
        let localFile = await database.fetchLocalBookFile(instanceId: instanceId, bookId: bookId)
      else { return nil }

      let derivedDirectory = BookStorageLayout.bookDirectoryURL(
        instanceId: instanceId, bookId: bookId)
      switch LocalBookLocation.from(
        relativePath: localFile.relativePath, libraryId: localFile.libraryId)
      {
      case .managed:
        guard
          let file = LocalBookLocation.from(
            relativePath: localFile.relativePath, libraryId: localFile.libraryId
          ).unresolvedFileURL(linkedRoot: nil),
          FileManager.default.fileExists(atPath: file.path)
        else { return nil }
        return .localManaged(file: file, derivedDirectory: derivedDirectory)

      case .linked(let libraryId, _):
        guard
          let source = await database.fetchLocalSource(
            instanceId: instanceId, libraryId: libraryId),
          let root = try? await LocalFolderAccessManager.shared.retainedRootURL(for: source),
          let file = LocalBookLocation.from(
            relativePath: localFile.relativePath, libraryId: libraryId
          ).unresolvedFileURL(linkedRoot: root),
          FileManager.default.fileExists(atPath: file.path)
        else { return nil }
        return .localLinked(
          sourceID: libraryId,
          file: file,
          derivedDirectory: derivedDirectory
        )
      }
    }

    guard await OfflineManager.shared.isBookDownloaded(bookId: bookId, instanceId: instanceId)
    else { return nil }
    return .downloaded(
      bookDirectory: BookStorageLayout.bookDirectoryURL(instanceId: instanceId, bookId: bookId))
  }

  /// Whether the book's content is already readable on device (downloaded or local).
  func isLocallyReadable(instanceId: String, bookId: String) async -> Bool {
    await resolveSource(instanceId: instanceId, bookId: bookId) != nil
  }

  func webPubRootURL(instanceId: String, bookId: String) async -> URL? {
    guard let source = await resolveSource(instanceId: instanceId, bookId: bookId) else {
      return nil
    }
    let root = BookStorageLayout.webPubRootDirectoryURL(bookDir: source.derivedDirectory)
    return FileManager.default.fileExists(atPath: root.path) ? root : nil
  }

  func pdfURL(instanceId: String, bookId: String) async -> URL? {
    guard let source = await resolveSource(instanceId: instanceId, bookId: bookId) else {
      return nil
    }
    return pdfURL(for: source)
  }

  private func pdfURL(for source: BookContentSource) -> URL? {
    if let localFile = source.localOriginalFileURL {
      return localFile.pathExtension.lowercased() == "pdf" ? localFile : nil
    }
    let file = source.derivedDirectory.appendingPathComponent(BookStorageLayout.pdfFileName)
    return FileManager.default.fileExists(atPath: file.path) ? file : nil
  }

  // MARK: - Page Images

  /// Resolves a page from locally readable content with one source lookup.
  /// Local PDFs return `.pdf` even when a rendered page file exists, so the
  /// caller routes through `DivinaPdfRenderService` for stamp validation.
  func localPageContent(
    instanceId: String, bookId: String, page: BookPage
  ) async throws -> LocalPageContent? {
    guard let source = await resolveSource(instanceId: instanceId, bookId: bookId) else {
      return nil
    }
    if let documentURL = pdfURL(for: source) {
      return .pdf(documentURL: documentURL)
    }
    guard let imageURL = try await pageImageURL(for: source, instanceId: instanceId, bookId: bookId, page: page)
    else { return nil }
    return .image(imageURL)
  }

  func pageImageURL(
    instanceId: String, bookId: String, pageNumber: Int, fileExtension: String
  ) async throws -> URL? {
    guard let source = await resolveSource(instanceId: instanceId, bookId: bookId) else {
      return nil
    }
    let dir = source.derivedDirectory

    let file = BookStorageLayout.renderedPageFileURL(
      bookDir: dir, pageNumber: pageNumber, fileExtension: fileExtension)
    if FileManager.default.fileExists(atPath: file.path) {
      return file
    }
    if let database = try? await DatabaseOperator.database() {
      let pages = await database.fetchPages(id: bookId, instanceId: instanceId)
      if let page = pages?.first(where: { $0.number == pageNumber }) {
        return try await pageImageURL(instanceId: instanceId, bookId: bookId, page: page)
      }
    }
    return nil
  }

  func pageImageURL(
    instanceId: String, bookId: String, page: BookPage
  ) async throws -> URL? {
    guard let source = await resolveSource(instanceId: instanceId, bookId: bookId) else {
      return nil
    }
    return try await pageImageURL(for: source, instanceId: instanceId, bookId: bookId, page: page)
  }

  private func pageImageURL(
    for source: BookContentSource, instanceId: String, bookId: String, page: BookPage
  ) async throws -> URL? {
    let dir = source.derivedDirectory

    for file in BookStorageLayout.offlinePageImageFileURLs(bookDir: dir, page: page) {
      if FileManager.default.fileExists(atPath: file.path) {
        return file
      }
    }

    let cache = pageImageCache(for: instanceId)
    if await cache.hasImage(bookId: bookId, page: page) {
      return cache.imageFileURL(bookId: bookId, page: page)
    }

    guard let archiveFile = archivedPageSourceURL(for: source) else {
      return nil
    }

    do {
      let data = try await archivedPageData(from: archiveFile, page: page)

      await cache.storeImageData(data, bookId: bookId, page: page)
      let cachedURL = cache.imageFileURL(bookId: bookId, page: page)
      return FileManager.default.fileExists(atPath: cachedURL.path) ? cachedURL : nil
    } catch {
      logger.error(
        "❌ Failed to materialize archived page \(page.number) for book \(bookId): \(error)"
      )
      throw error
    }
  }

  func cachedPageImageURL(instanceId: String, bookId: String, page: BookPage) async -> URL? {
    let cache = pageImageCache(for: instanceId)
    guard await cache.hasImage(bookId: bookId, page: page) else { return nil }
    return cache.imageFileURL(bookId: bookId, page: page)
  }

  func fillMissingPageDimensions(
    instanceId: String,
    bookId: String,
    pages: [BookPage]
  ) async -> [BookPage] {
    let pagesMissingDimensions = pages.filter { !$0.hasValidDimensions }
    guard !pagesMissingDimensions.isEmpty else { return pages }

    let source = await resolveSource(instanceId: instanceId, bookId: bookId)
    // Partial downloads still keep pages and archives in the book directory.
    let bookDir =
      source?.derivedDirectory
      ?? BookStorageLayout.bookDirectoryURL(instanceId: instanceId, bookId: bookId)
    let cache = pageImageCache(for: instanceId)
    var localFileURLsByEntryPath: [String: URL] = [:]

    for page in pagesMissingDimensions {
      let candidateURLs =
        BookStorageLayout.offlinePageImageFileURLs(bookDir: bookDir, page: page) + [
          cache.imageFileURL(bookId: bookId, page: page)
        ]
      if let fileURL = candidateURLs.first(where: {
        FileManager.default.fileExists(atPath: $0.path)
      }) {
        localFileURLsByEntryPath[page.fileName] = fileURL
      }
    }

    var pixelSizesByEntryPath = await Task.detached(priority: .userInitiated) {
      localFileURLsByEntryPath.reduce(into: [String: CGSize]()) { result, item in
        if let pixelSize = ArchiveExtractionService.imagePixelSize(at: item.value) {
          result[item.key] = pixelSize
        }
      }
    }.value

    let unresolvedEntryPaths = Set(
      pagesMissingDimensions.lazy
        .map(\.fileName)
        .filter { pixelSizesByEntryPath[$0] == nil }
    )

    let archiveFile =
      source.flatMap { archivedPageSourceURL(for: $0) }
      ?? BookStorageLayout.existingArchivedPageSourceURL(in: bookDir)
    if !unresolvedEntryPaths.isEmpty, let archiveFile {
      do {
        let archivePixelSizes = try await Task.detached(priority: .userInitiated) {
          try ArchiveExtractionService.imagePixelSizes(
            from: archiveFile,
            entryPaths: unresolvedEntryPaths,
            normalizePath: BookStorageLayout.normalizeArchivePath
          )
        }.value
        pixelSizesByEntryPath.merge(archivePixelSizes) { current, _ in current }
      } catch {
        logger.warning(
          "⚠️ Failed to read missing page dimensions from archive for book \(bookId): \(error)"
        )
      }
    }

    guard !pixelSizesByEntryPath.isEmpty else { return pages }

    var resolvedCount = 0
    let resolvedPages = pages.map { page in
      guard !page.hasValidDimensions,
        let pixelSize = pixelSizesByEntryPath[page.fileName]
      else {
        return page
      }

      resolvedCount += 1
      return page.withDimensions(
        width: Int(pixelSize.width),
        height: Int(pixelSize.height)
      )
    }
    guard resolvedCount > 0 else { return pages }

    if let database = await DatabaseOperator.databaseIfConfigured() {
      await database.updateBookPages(
        bookId: bookId,
        instanceId: instanceId,
        pages: resolvedPages
      )
    }

    if BookStorageLayout.existingArchivedPageSourceURL(in: bookDir) != nil {
      do {
        try BookStorageLayout.writeArchivePagesSidecar(resolvedPages, to: bookDir)
      } catch {
        logger.warning(
          "⚠️ Failed to persist resolved page dimensions sidecar for book \(bookId): \(error)"
        )
      }
    }

    logger.info(
      "✅ Filled missing page dimensions for book \(bookId): resolved=\(resolvedCount), missing=\(pagesMissingDimensions.count - resolvedCount)"
    )
    return resolvedPages
  }

  // MARK: - Derived Artifacts

  func readPDFRenderStamp(instanceId: String, bookId: String) async -> String? {
    guard let source = await resolveSource(instanceId: instanceId, bookId: bookId) else {
      return nil
    }
    let file = source.derivedDirectory.appendingPathComponent(
      BookStorageLayout.pdfRenderStampFileName
    )
    guard FileManager.default.fileExists(atPath: file.path) else { return nil }
    guard let data = try? Data(contentsOf: file) else { return nil }
    return String(data: data, encoding: .utf8)?
      .trimmingCharacters(in: .whitespacesAndNewlines)
  }

  func writePDFRenderStamp(instanceId: String, bookId: String, stamp: String) async throws {
    guard let source = await resolveSource(instanceId: instanceId, bookId: bookId) else {
      throw CocoaError(.fileNoSuchFile)
    }
    let dir = source.derivedDirectory
    BookStorageLayout.ensureDirectoryExists(at: dir)
    let file = dir.appendingPathComponent(BookStorageLayout.pdfRenderStampFileName)
    guard let data = stamp.data(using: .utf8) else {
      throw CocoaError(.fileWriteInapplicableStringEncoding)
    }
    try data.write(to: file, options: .atomic)
    BookStorageLayout.excludeFromBackupIfNeeded(at: file)
  }

  /// Generation stamp whose page dimensions and TOC were persisted to GRDB.
  /// Written only after metadata persistence succeeds, so a failure or kill
  /// leaves the next open retrying.
  func readPDFMetadataStamp(instanceId: String, bookId: String) async -> String? {
    guard let source = await resolveSource(instanceId: instanceId, bookId: bookId) else {
      return nil
    }
    let file = source.derivedDirectory.appendingPathComponent(
      BookStorageLayout.pdfMetadataStampFileName
    )
    guard FileManager.default.fileExists(atPath: file.path) else { return nil }
    guard let data = try? Data(contentsOf: file) else { return nil }
    return String(data: data, encoding: .utf8)?
      .trimmingCharacters(in: .whitespacesAndNewlines)
  }

  func writePDFMetadataStamp(instanceId: String, bookId: String, stamp: String) async {
    guard let source = await resolveSource(instanceId: instanceId, bookId: bookId) else { return }
    let dir = source.derivedDirectory
    BookStorageLayout.ensureDirectoryExists(at: dir)
    let file = dir.appendingPathComponent(BookStorageLayout.pdfMetadataStampFileName)
    guard let data = stamp.data(using: .utf8) else { return }
    do {
      try data.write(to: file)
      BookStorageLayout.excludeFromBackupIfNeeded(at: file)
    } catch {
      logger.error("❌ Failed to write PDF metadata stamp for book \(bookId): \(error)")
    }
  }

  // MARK: - EPUB WebPub Preparation

  /// Coalesces concurrent preparation requests for the same book and runs
  /// archive extraction off-actor into a staging directory before swapping.
  /// The shared task is cancelled once its last waiting reader leaves.
  func prepareWebPubIfNeeded(instanceId: String, info: DownloadInfo) async throws -> Bool {
    guard case .epubWebPub = info.kind else { return false }
    let key = "\(instanceId)_\(info.bookId)"
    let id: UUID
    let task: Task<Bool, Error>
    if var entry = webPubPreparations[key] {
      id = entry.id
      task = entry.task
      entry.waiters += 1
      webPubPreparations[key] = entry
    } else {
      let newId = UUID()
      let newTask = Task {
        try await self.performWebPubPreparation(instanceId: instanceId, info: info)
      }
      id = newId
      task = newTask
      webPubPreparations[key] = WebPubPreparation(
        id: newId, task: newTask, waiters: 1, cancelledWaiters: 0)
    }
    defer {
      finishWebPubPreparationWaiter(key: key, id: id)
    }
    return try await withTaskCancellationHandler {
      try await task.value
    } onCancel: {
      Task { await self.cancelWebPubPreparationWaiter(key: key, id: id) }
    }
  }

  private func finishWebPubPreparationWaiter(key: String, id: UUID) {
    guard var entry = webPubPreparations[key], entry.id == id else { return }
    entry.waiters -= 1
    if entry.waiters <= 0 {
      webPubPreparations.removeValue(forKey: key)
    } else {
      webPubPreparations[key] = entry
    }
  }

  private func cancelWebPubPreparationWaiter(key: String, id: UUID) {
    guard var entry = webPubPreparations[key], entry.id == id else { return }
    entry.cancelledWaiters += 1
    if entry.cancelledWaiters >= entry.waiters {
      webPubPreparations.removeValue(forKey: key)
      entry.task.cancel()
    } else {
      webPubPreparations[key] = entry
    }
  }

  private func performWebPubPreparation(instanceId: String, info: DownloadInfo) async throws -> Bool {
    guard let source = await resolveSource(instanceId: instanceId, bookId: info.bookId) else {
      return false
    }
    let bookDir = source.derivedDirectory
    let stampURL = bookDir.appendingPathComponent(".webpub-source-stamp")
    let webPubRoot = BookStorageLayout.webPubRootDirectoryURL(bookDir: bookDir)
    let epubFile: URL
    var sourceStamp: String?
    if let localFile = source.localOriginalFileURL {
      epubFile = localFile
      if !source.ownsSourceFile {
        let values = try? localFile.resourceValues(forKeys: [
          .fileSizeKey, .contentModificationDateKey,
        ])
        if let size = values?.fileSize, let mtime = values?.contentModificationDate {
          sourceStamp =
            "\(Self.webPubSourceStampVersion):\(size):\(Int64((mtime.timeIntervalSince1970 * 1000).rounded()))"
        }
        if let sourceStamp,
          let existingStamp = try? String(contentsOf: stampURL, encoding: .utf8),
          existingStamp == sourceStamp,
          FileManager.default.fileExists(atPath: webPubRoot.path)
        {
          return false
        }
      }
    } else if let existing = BookStorageLayout.existingEpubFileURL(in: bookDir) {
      epubFile = existing
    } else {
      // Already extracted in a previous session.
      return false
    }

    var manifest = try? BookStorageLayout.readWebPubManifestSidecar(from: bookDir)
    if manifest == nil {
      manifest = try? await DatabaseOperator.database().fetchWebPubManifest(
        bookId: info.bookId,
        instanceId: instanceId
      )
    }
    guard let manifest else {
      throw AppErrorType.missingRequiredData(
        message: "Missing WebPub manifest for offline EPUB extraction."
      )
    }

    try Task.checkCancellation()
    let currentPrefix = "webpub.tmp-\(Self.webPubSessionToken)-"
    if let siblings = try? FileManager.default.contentsOfDirectory(
      at: bookDir, includingPropertiesForKeys: nil, options: [])
    {
      for sibling in siblings
      where sibling.lastPathComponent.hasPrefix("webpub.tmp-")
        && !sibling.lastPathComponent.hasPrefix(currentPrefix)
      {
        try? FileManager.default.removeItem(at: sibling)
      }
    }
    let stagingRoot = bookDir.appendingPathComponent(
      "\(currentPrefix)\(UUID().uuidString)", isDirectory: true)
    defer {
      try? FileManager.default.removeItem(at: stagingRoot)
    }
    do {
      try await Self.extractEpubToWebPub(
        epubFile: epubFile,
        manifest: manifest,
        stagingRoot: stagingRoot
      )
    } catch {
      let fileSize =
        (try? epubFile.resourceValues(forKeys: [.fileSizeKey]))?.fileSize ?? -1
      var magicHex = "unreadable"
      if let handle = try? FileHandle(forReadingFrom: epubFile) {
        if let head = try? handle.read(upToCount: 16), !head.isEmpty {
          magicHex = head.map { String(format: "%02x", $0) }.joined()
        }
        try? handle.close()
      }
      logger.error(
        "❌ EPUB WebPub extraction failed for book \(info.bookId), epubFile=\(epubFile.lastPathComponent), epubFileSize=\(fileSize), magic=\(magicHex), error=\(error.diagnosticDescription)"
      )
      await discardCorruptEpubIfUnreadable(
        epubFile: epubFile,
        bookId: info.bookId,
        instanceId: instanceId,
        source: source
      )
      throw error
    }
    try Task.checkCancellation()

    // Atomically swap the freshly extracted tree into place after full success.
    if FileManager.default.fileExists(atPath: webPubRoot.path) {
      _ = try FileManager.default.replaceItemAt(webPubRoot, withItemAt: stagingRoot)
    } else {
      try FileManager.default.moveItem(at: stagingRoot, to: webPubRoot)
    }
    if !source.ownsSourceFile {
      try? FileManager.default.removeItem(
        at: bookDir.appendingPathComponent(BookStorageLayout.webPubManifestFileName))
    }
    if let sourceStamp {
      try? sourceStamp.write(to: stampURL, atomically: true, encoding: .utf8)
      BookStorageLayout.excludeFromBackupIfNeeded(at: stampURL)
    } else {
      try? FileManager.default.removeItem(at: stampURL)
    }

    // Only download artifacts are disposable after extraction; user-owned
    // local EPUBs stay intact.
    if source.ownsSourceFile {
      do {
        try FileManager.default.removeItem(at: epubFile)
      } catch {
        logger.warning("⚠️ Failed to remove prepared EPUB file for book \(info.bookId): \(error)")
      }
      await OfflineManager.shared.refreshDownloadedBookSize(
        instanceId: instanceId, bookId: info.bookId)
    }

    return true
  }

  // MARK: - Archive Validation & Extraction

  func validateEpubArchiveFile(_ epubFile: URL, bookId: String) async throws {
    let paths = try await archivePathIndex(for: epubFile)
    guard !paths.isEmpty else {
      throw AppErrorType.dataCorrupted(
        message: "Downloaded EPUB archive has no readable entries."
      )
    }
  }

  func validateImageArchiveFile(
    archiveFile: URL,
    pages: [BookPage]
  ) async throws {
    guard !pages.isEmpty else {
      throw AppErrorType.missingRequiredData(
        message: "Book page metadata is empty for offline archive validation."
      )
    }

    let requiredPaths = try BookStorageLayout.requiredArchivePaths(for: pages)
    let availablePathsByNormalizedPath = try await archivePathIndex(for: archiveFile)
    let availablePaths = Set(availablePathsByNormalizedPath.keys)

    guard requiredPaths.isSubset(of: availablePaths) else {
      let missingPage = pages.first { page in
        guard let normalizedPath = BookStorageLayout.normalizeArchivePath(page.fileName) else {
          return true
        }
        return !availablePaths.contains(normalizedPath)
      }
      let missingPath = missingPage?.fileName ?? "unknown"
      throw AppErrorType.missingRequiredData(
        message: "Archive is missing page resource: \(missingPath)."
      )
    }
  }

  private func archivedPageSourceURL(for source: BookContentSource) -> URL? {
    if let localFile = source.localOriginalFileURL {
      return localFile.pathExtension.lowercased() == "pdf" ? nil : localFile
    }
    return BookStorageLayout.existingArchivedPageSourceURL(in: source.derivedDirectory)
  }

  @concurrent
  private static func extractEpubToWebPub(
    epubFile: URL,
    manifest: WebPubPublication,
    stagingRoot: URL
  ) async throws {
    BookStorageLayout.ensureDirectoryExists(at: stagingRoot)
    BookStorageLayout.excludeFromBackupIfNeeded(at: stagingRoot)

    let resourceLinks = collectWebPubResourceLinks(from: manifest)
    let hrefs = Array(Set(resourceLinks))

    guard !hrefs.isEmpty else { return }

    // Komga already normalizes EPUB hrefs to publication resource keys.
    var archivePathToDestination: [String: URL] = [:]
    for href in hrefs {
      guard let archivePath = BookStorageLayout.manifestResourcePath(from: href),
        let normalizedArchivePath = BookStorageLayout.normalizeArchivePath(archivePath)
      else { continue }
      let destination = BookStorageLayout.webPubResourceURL(root: stagingRoot, href: href)
      guard BookStorageLayout.isContained(destination, in: stagingRoot) else {
        throw AppErrorType.invalidFileURL(url: href)
      }
      archivePathToDestination[normalizedArchivePath] = destination
    }

    let extracted = try ArchiveExtractionService.extractFiles(
      from: epubFile,
      destinationsByArchivePath: archivePathToDestination,
      normalizePath: BookStorageLayout.normalizeArchivePath
    )
    revealObfuscatedFonts(in: epubFile, extracted: extracted)

    let extractedPaths = Set(extracted.map(\.archivePath))
    for link in manifest.readingOrder {
      guard let href = link.href,
        let path = BookStorageLayout.manifestResourcePath(from: href),
        let normalized = BookStorageLayout.normalizeArchivePath(path),
        extractedPaths.contains(normalized)
      else {
        throw AppErrorType.dataCorrupted(
          message: "Offline EPUB files are incomplete. Please delete and re-download this book.")
      }
    }

    for file in extracted {
      guard BookStorageLayout.isContained(file.destination, in: stagingRoot) else {
        throw AppErrorType.invalidFileURL(url: file.destination.path)
      }
      BookStorageLayout.excludeFromBackupIfNeeded(at: file.destination.deletingLastPathComponent())
      BookStorageLayout.excludeFromBackupIfNeeded(at: file.destination)
    }
  }

  /// IDPF / Adobe font obfuscation is part of the EPUB container format, not
  /// DRM: reveal those fonts in the disposable WebPub tree so both WebView and
  /// CoreText can load embedded fonts. Source EPUB files are never modified.
  /// Bump when extraction output changes so local originals re-extract once
  /// (v2: reveal IDPF/Adobe-obfuscated fonts).
  private static let webPubSourceStampVersion = "v2"

  private static func revealObfuscatedFonts(
    in epubFile: URL,
    extracted: [ArchiveExtractionService.ExtractedFile]
  ) {
    let logger = AppLogger(.offline)
    // `META-INF/*` sit at the front of the archive, so one pass usually stops after a few KB.
    var encryptionData: Data?
    var containerData: Data?
    try? ArchiveExtractionService.readEntries(
      from: epubFile,
      entryPaths: ["META-INF/encryption.xml", "META-INF/container.xml"],
      normalizePath: BookStorageLayout.normalizeArchivePath
    ) { path, data in
      switch path {
      case "META-INF/encryption.xml": encryptionData = data
      case "META-INF/container.xml": containerData = data
      default: break
      }
      return encryptionData == nil || containerData == nil
    }
    guard let encryptionData else { return }
    let obfuscated = EpubFontObfuscation.obfuscatedPaths(
      in: encryptionData,
      normalizePath: BookStorageLayout.normalizeArchivePath
    )
    guard !obfuscated.isEmpty else { return }
    let matched = extracted.filter { obfuscated[$0.archivePath] != nil }
    guard !matched.isEmpty, let containerData else { return }

    let identifiers = EpubFontObfuscation.publicationIdentifiers(containerXML: containerData) { packagePath in
      // `readEntries` normalizes archive paths, so `./OEBPS/content.opf` spellings still match.
      var packageData: Data?
      try? ArchiveExtractionService.readEntries(
        from: epubFile,
        entryPaths: [packagePath],
        normalizePath: BookStorageLayout.normalizeArchivePath
      ) { _, data in
        packageData = data
        return false
      }
      return packageData
    }
    let keys = EpubFontObfuscation.makeKeys(identifiers: identifiers)
    guard !keys.isEmpty else {
      logger.debug("EPUB font obfuscation found but no usable dc:identifier keys")
      return
    }

    for file in matched {
      guard let algorithm = obfuscated[file.archivePath] else { continue }
      do {
        let handle = try FileHandle(forUpdating: file.destination)
        defer { try? handle.close() }
        let header = try handle.read(upToCount: algorithm.obfuscatedSpan) ?? Data()
        guard let revealed = EpubFontObfuscation.revealHeader(header, algorithm: algorithm, keys: keys) else {
          logger.debug("No EPUB font obfuscation key matched \(file.archivePath)")
          continue
        }
        try handle.seek(toOffset: 0)
        try handle.write(contentsOf: revealed)
      } catch {
        logger.debug("Failed to reveal EPUB font \(file.archivePath): \(error.localizedDescription)")
      }
    }
  }

  /// Self-heal after a failed reader-open extraction for disposable downloads:
  /// if the EPUB file itself is not a readable archive, remove it and mark the
  /// book as failed so the next open re-downloads. User-owned local files are
  /// never deleted or reclassified as failed downloads.
  private func discardCorruptEpubIfUnreadable(
    epubFile: URL,
    bookId: String,
    instanceId: String,
    source: BookContentSource
  ) async {
    guard source.ownsSourceFile else { return }
    do {
      try await validateEpubArchiveFile(epubFile, bookId: bookId)
    } catch {
      logger.warning(
        "🧹 Removing corrupt EPUB and resetting download state for book \(bookId): \(error.diagnosticDescription)"
      )
      try? FileManager.default.removeItem(at: epubFile)
      await OfflineManager.shared.markBookFailed(
        bookId: bookId,
        instanceId: instanceId,
        message: "Downloaded EPUB file is corrupt or unreadable. Please retry downloading this book."
      )
    }
  }

  private static func collectWebPubResourceLinks(from manifest: WebPubPublication) -> [String] {
    let collections = [
      manifest.readingOrder,
      manifest.resources,
      manifest.images,
      manifest.links,
      manifest.pageList,
      manifest.toc,
      manifest.landmarks,
    ]

    return collections.flatMap { links in
      links.compactMap { link in
        guard let href = link.href, !href.isEmpty else { return nil }
        if link.templated == true { return nil }
        if href.hasPrefix("#") || href.hasPrefix("data:") { return nil }
        return href
      }
    }
  }

  // MARK: - Page & Archive Caches

  private func pageImageCache(for instanceId: String) -> ImageCache {
    let key = instanceId.isEmpty ? "default" : instanceId
    if let cache = pageImageCachesByInstanceId[key] {
      return cache
    }

    let cache = ImageCache(instanceId: key)
    pageImageCachesByInstanceId[key] = cache
    return cache
  }

  private func archivePathIndex(
    for archiveFile: URL,
    priority: TaskPriority = .utility
  ) async throws -> [String: String] {
    let key = Self.archivePathIndexCacheKey(for: archiveFile)
    if let cachedIndex = archivePathIndexesByCacheKey[key] {
      return cachedIndex
    }

    let index = try await Task.detached(priority: priority) {
      try ArchiveExtractionService.regularArchivePaths(
        in: archiveFile,
        normalizePath: BookStorageLayout.normalizeArchivePath
      )
    }.value

    archivePathIndexesByCacheKey = archivePathIndexesByCacheKey.filter {
      $0.key.path != key.path
    }

    if archivePathIndexesByCacheKey.count >= Self.archivePathIndexCacheLimit,
      let evictedKey = archivePathIndexesByCacheKey.keys.first
    {
      archivePathIndexesByCacheKey.removeValue(forKey: evictedKey)
    }
    archivePathIndexesByCacheKey[key] = index
    return index
  }

  private func archivedPageData(from archiveFile: URL, page: BookPage) async throws -> Data {
    do {
      return try await Self.archiveEntryData(
        from: archiveFile,
        entryPath: page.fileName,
        priority: .userInitiated
      )
    } catch {
      guard let normalizedPath = BookStorageLayout.normalizeArchivePath(page.fileName) else {
        throw error
      }

      let archivePathIndex = try await archivePathIndex(
        for: archiveFile,
        priority: .userInitiated
      )
      guard let fallbackEntryPath = archivePathIndex[normalizedPath],
        fallbackEntryPath != page.fileName
      else {
        throw error
      }

      return try await Self.archiveEntryData(
        from: archiveFile,
        entryPath: fallbackEntryPath,
        priority: .userInitiated
      )
    }
  }

  private static func archiveEntryData(
    from archiveFile: URL,
    entryPath: String,
    priority: TaskPriority
  ) async throws -> Data {
    try await Task.detached(priority: priority) {
      try ArchiveExtractionService.fileData(
        from: archiveFile,
        entryPath: entryPath
      )
    }.value
  }

  private static func archivePathIndexCacheKey(for fileURL: URL) -> ArchivePathIndexCacheKey {
    let values = try? fileURL.resourceValues(forKeys: [
      .fileSizeKey,
      .contentModificationDateKey,
    ])

    return ArchivePathIndexCacheKey(
      path: fileURL.standardizedFileURL.path,
      fileSize: Int64(values?.fileSize ?? -1),
      modificationTime: values?.contentModificationDate?.timeIntervalSinceReferenceDate ?? -1,
      inode: BookStorageLayout.fileInode(for: fileURL) ?? -1
    )
  }
}
