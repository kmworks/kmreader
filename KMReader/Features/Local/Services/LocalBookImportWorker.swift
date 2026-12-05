//
// LocalBookImportWorker.swift
//
//

import CryptoKit
import Foundation

/// Performs security-scoped reads, coordinated copies, hashing, and metadata
/// extraction for local imports off the main actor and cache actors.
nonisolated enum LocalBookImportWorker {
  private static let supportedExtensions: Set<String> = ["cbz", "cbr", "zip", "rar", "pdf"]

  struct PreparedImport: Sendable {
    let bookId: String
    let sourceFileName: String
    let destination: URL
    let fileSize: Int64
    let fileMtime: Date?
    let partialHash: String
    let fullHash: String
    let metadata: ExtractedLocalBookMetadata
  }

  enum Outcome: Sendable {
    case duplicate
    case prepared(PreparedImport)
  }

  @concurrent
  static func prepareImport(
    from url: URL,
    database: DatabaseOperator
  ) async throws -> Outcome {
    let accessing = url.startAccessingSecurityScopedResource()
    defer {
      if accessing {
        url.stopAccessingSecurityScopedResource()
      }
    }

    let ext = url.pathExtension.lowercased()
    guard supportedExtensions.contains(ext) else {
      throw AppErrorType.operationFailed(
        message: "Unsupported file format: \(ext.isEmpty ? url.lastPathComponent : ext)")
    }

    let root = try BookStorageLayout.localLibraryDirectory()
    let instanceId = LocalInstance.instanceId
    let (partialHash, fullHash) = try await hashes(for: url)

    if let existing = await database.fetchLocalBookFileByFullHash(
      instanceId: instanceId, fullHash: fullHash)
    {
      let existingURL = root.appendingPathComponent(existing.relativePath)
      if FileManager.default.fileExists(atPath: existingURL.path) {
        return .duplicate
      }
    }

    let existingPaths = Set(
      (try await database.fetchLocalBookFiles(
        instanceId: instanceId, libraryId: LocalInstance.defaultLibraryId))
        .map(\.relativePath)
    )
    let bookId = UUID().uuidString
    let destination = availableDestinationURL(
      in: root,
      originalFileName: url.lastPathComponent,
      fallbackStem: bookId,
      ext: ext,
      reservedPaths: existingPaths
    )
    let stagingURL = root.appendingPathComponent(".\(bookId).importing")

    do {
      try coordinatedCopy(from: url, to: stagingURL)
      try FileManager.default.moveItem(at: stagingURL, to: destination)
      let metadata = try await LocalMetadataExtractor.extract(
        from: destination,
        fallbackTitle: url.lastPathComponent
      )
      let attributes = try? FileManager.default.attributesOfItem(atPath: destination.path)
      let fileSize = (attributes?[.size] as? NSNumber)?.int64Value ?? 0
      let fileMtime = attributes?[.modificationDate] as? Date

      return .prepared(
        PreparedImport(
          bookId: bookId,
          sourceFileName: url.lastPathComponent,
          destination: destination,
          fileSize: fileSize,
          fileMtime: fileMtime,
          partialHash: partialHash,
          fullHash: fullHash,
          metadata: metadata
        )
      )
    } catch {
      try? FileManager.default.removeItem(at: stagingURL)
      try? FileManager.default.removeItem(at: destination)
      throw error
    }
  }

  /// Builds a readable, filesystem-safe destination under `LocalLibrary/`,
  /// suffixing `-2`, `-3`, … when a file on disk or in GRDB uses the name.
  static func availableDestinationURL(
    in root: URL,
    originalFileName: String,
    fallbackStem: String,
    ext: String,
    reservedPaths: Set<String> = []
  ) -> URL {
    let rawStem = (originalFileName as NSString).deletingPathExtension
    let invalidCharacters = CharacterSet(charactersIn: "/:\\\0")
      .union(.controlCharacters)
      .union(.newlines)
    let sanitized = rawStem.components(separatedBy: invalidCharacters)
      .joined(separator: " ")
      .trimmingCharacters(in: CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: ".")))
    let baseStem = sanitized.isEmpty ? fallbackStem : sanitized

    let fileManager = FileManager.default
    func isTaken(_ name: String) -> Bool {
      reservedPaths.contains(name) || fileManager.fileExists(atPath: root.appendingPathComponent(name).path)
    }

    var candidateName = "\(baseStem).\(ext)"
    var suffix = 2
    while isTaken(candidateName) {
      candidateName = "\(baseStem)-\(suffix).\(ext)"
      suffix += 1
    }
    return root.appendingPathComponent(candidateName)
  }

  /// Returns `(partialHash, fullHash)` using a coordinated read, verifying the
  /// file did not change while it was being hashed.
  @concurrent
  static func hashes(for fileURL: URL) async throws -> (partial: String, full: String) {
    var result: (String, String)?
    var accessorError: Error?
    var coordinatedError: NSError?
    NSFileCoordinator().coordinate(
      readingItemAt: fileURL,
      options: [.withoutChanges],
      error: &coordinatedError
    ) { coordinatedURL in
      do {
        result = try computeHashes(for: coordinatedURL)
      } catch {
        accessorError = error
      }
    }

    if let accessorError {
      throw accessorError
    }
    if let coordinatedError {
      throw coordinatedError
    }
    guard let result else {
      throw AppErrorType.operationFailed(
        message: "Unable to read \(fileURL.lastPathComponent).")
    }
    return result
  }

  private static func coordinatedCopy(from sourceURL: URL, to destination: URL) throws {
    var accessorError: Error?
    var coordinatedError: NSError?
    NSFileCoordinator().coordinate(
      readingItemAt: sourceURL,
      options: [],
      error: &coordinatedError
    ) { coordinatedURL in
      do {
        try FileManager.default.copyItem(at: coordinatedURL, to: destination)
      } catch {
        accessorError = error
      }
    }

    if let accessorError {
      throw accessorError
    }
    if let coordinatedError {
      throw coordinatedError
    }
  }

  private static func computeHashes(for fileURL: URL) throws -> (partial: String, full: String) {
    func fingerprint() throws -> (Int64, Date?) {
      let attributes = try FileManager.default.attributesOfItem(atPath: fileURL.path)
      let size = (attributes[.size] as? NSNumber)?.int64Value ?? 0
      return (size, attributes[.modificationDate] as? Date)
    }

    let (size, mtime) = try fingerprint()
    let chunkSize = 64 * 1024

    let handle = try FileHandle(forReadingFrom: fileURL)
    defer { try? handle.close() }

    let head = try handle.read(upToCount: chunkSize) ?? Data()
    var tail = Data()
    if size > Int64(chunkSize) {
      try handle.seek(toOffset: UInt64(size - Int64(chunkSize)))
      tail = try handle.read(upToCount: chunkSize) ?? Data()
    }

    var partialHasher = SHA256()
    partialHasher.update(data: Data("\(size):".utf8))
    partialHasher.update(data: head)
    partialHasher.update(data: tail)
    let partial = partialHasher.finalize().map { String(format: "%02x", $0) }.joined()

    try handle.seek(toOffset: 0)
    var fullHasher = SHA256()
    while true {
      let chunk = try handle.read(upToCount: 1024 * 1024) ?? Data()
      if chunk.isEmpty { break }
      fullHasher.update(data: chunk)
    }
    let full = fullHasher.finalize().map { String(format: "%02x", $0) }.joined()

    let (sizeAfter, mtimeAfter) = try fingerprint()
    guard sizeAfter == size, mtimeAfter == mtime else {
      throw AppErrorType.operationFailed(
        message: "File changed while being read: \(fileURL.lastPathComponent).")
    }
    return (partial, full)
  }
}
