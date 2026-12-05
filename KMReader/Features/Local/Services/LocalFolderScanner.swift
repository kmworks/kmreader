//
// LocalFolderScanner.swift
//
//

import Foundation

/// Scans a linked folder library in place: root files become oneshots and
/// first-level subfolders become multi-book series.
nonisolated enum LocalFolderScanner {
  static let supportedExtensions: Set<String> = ["cbz", "cbr", "zip", "rar", "pdf", "epub"]

  private static let numberPatterns: [NSRegularExpression] = {
    let patterns = [
      #"(?i)\b(?:vol(?:ume)?\.?|v|ch(?:apter)?\.?|#)\s*(\d+(?:\.\d+)?)\b"#,
      #"(?:^|\s|-)(\d+(?:\.\d+)?)(?:\s|$|-)"#,
    ]
    return patterns.compactMap { try? NSRegularExpression(pattern: $0) }
  }()

  struct ScannedLinkedFile: Sendable {
    let url: URL
    let relativePath: String
    let seriesFolder: String?
    let fileSize: Int64
    let fileMtime: Date?
  }

  struct FolderScanResult: Sendable {
    let files: [ScannedLinkedFile]
    /// True when iCloud / File Provider placeholders are present but not yet
    /// downloaded locally; pruning must be skipped so evicted books survive.
    let hasEvictedItems: Bool
  }

  @concurrent
  static func scan(rootURL: URL, libraryId: String) async throws -> FolderScanResult {
    var result: FolderScanResult?
    var accessorError: Error?
    var coordinatedError: NSError?
    NSFileCoordinator().coordinate(
      readingItemAt: rootURL,
      options: [.withoutChanges],
      error: &coordinatedError
    ) { coordinatedRoot in
      do {
        result = try scanDirectory(coordinatedRoot, rootURL: rootURL, libraryId: libraryId)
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
      throw AppErrorType.operationFailed(message: "Unable to scan linked folder.")
    }
    return result
  }

  /// Whether the original file or its iCloud `.icloud` placeholder exists.
  static func originalOrPlaceholderExists(at url: URL) -> Bool {
    if FileManager.default.fileExists(atPath: url.path) {
      return true
    }
    let placeholder = url.deletingLastPathComponent()
      .appendingPathComponent(".\(url.lastPathComponent).icloud")
    return FileManager.default.fileExists(atPath: placeholder.path)
  }

  private static func scanDirectory(
    _ directory: URL,
    rootURL: URL,
    libraryId: String
  ) throws -> FolderScanResult {
    let fileManager = FileManager.default
    // Never skip errors here: an unreadable subfolder or broken symlink must
    // abort the scan so its books are not mistaken for deleted files.
    let entries = try fileManager.contentsOfDirectory(
      at: directory,
      includingPropertiesForKeys: [
        .isRegularFileKey, .isDirectoryKey, .isSymbolicLinkKey, .fileSizeKey,
        .contentModificationDateKey, .ubiquitousItemDownloadingStatusKey,
      ],
      options: []
    )

    var scanned: [ScannedLinkedFile] = []
    var subfolders: [URL] = []
    var hasEvictedItems = false

    for entry in entries {
      let name = entry.lastPathComponent
      if name == ".DS_Store" || name == "__MACOSX" || name.hasSuffix("-staging.\(entry.pathExtension)") {
        continue
      }
      if name.hasPrefix("."), name.hasSuffix(".icloud") {
        // Evicted File Provider placeholder (`.<name>.<ext>.icloud`).
        let realName = String(name.dropFirst().dropLast(".icloud".count))
        if supportedExtensions.contains((realName as NSString).pathExtension.lowercased()) {
          hasEvictedItems = true
        }
        continue
      }
      guard !name.hasPrefix(".") else { continue }

      let values = try entry.resourceValues(forKeys: [
        .isRegularFileKey, .isDirectoryKey, .isSymbolicLinkKey, .fileSizeKey,
        .contentModificationDateKey, .ubiquitousItemDownloadingStatusKey,
      ])
      if isEvicted(values.ubiquitousItemDownloadingStatus) {
        hasEvictedItems = true
      }

      if values.isSymbolicLink == true {
        var isDir: ObjCBool = false
        guard fileManager.fileExists(atPath: entry.path, isDirectory: &isDir) else {
          throw AppErrorType.fileNotFound(path: entry.path)
        }
        if isDir.boolValue {
          subfolders.append(entry)
        } else if supportedExtensions.contains(entry.pathExtension.lowercased()) {
          scanned.append(
            makeScannedFile(
              entry, rootURL: rootURL, libraryId: libraryId, seriesFolder: nil,
              size: values.fileSize ?? 0, mtime: values.contentModificationDate)
          )
        }
        continue
      }

      if values.isDirectory == true {
        subfolders.append(entry)
      } else if values.isRegularFile == true,
        supportedExtensions.contains(entry.pathExtension.lowercased())
      {
        scanned.append(
          makeScannedFile(
            entry, rootURL: rootURL, libraryId: libraryId, seriesFolder: nil,
            size: values.fileSize ?? 0, mtime: values.contentModificationDate)
        )
      }
    }

    for subfolder in subfolders {
      let folderName = subfolder.lastPathComponent
      let children = try fileManager.contentsOfDirectory(
        at: subfolder,
        includingPropertiesForKeys: [
          .isRegularFileKey, .fileSizeKey, .contentModificationDateKey,
          .ubiquitousItemDownloadingStatusKey,
        ],
        options: []
      )
      for child in children {
        let childName = child.lastPathComponent
        if childName == ".DS_Store" || childName.hasSuffix("-staging.\(child.pathExtension)") {
          continue
        }
        if childName.hasPrefix("."), childName.hasSuffix(".icloud") {
          let realName = String(childName.dropFirst().dropLast(".icloud".count))
          if supportedExtensions.contains((realName as NSString).pathExtension.lowercased()) {
            hasEvictedItems = true
          }
          continue
        }
        guard !childName.hasPrefix(".") else { continue }

        let values = try child.resourceValues(forKeys: [
          .isRegularFileKey, .fileSizeKey, .contentModificationDateKey,
          .ubiquitousItemDownloadingStatusKey,
        ])
        if isEvicted(values.ubiquitousItemDownloadingStatus) {
          hasEvictedItems = true
        }
        guard values.isRegularFile == true,
          supportedExtensions.contains(child.pathExtension.lowercased())
        else { continue }
        scanned.append(
          makeScannedFile(
            child, rootURL: rootURL, libraryId: libraryId, seriesFolder: folderName,
            size: values.fileSize ?? 0, mtime: values.contentModificationDate)
        )
      }
    }

    return FolderScanResult(files: scanned, hasEvictedItems: hasEvictedItems)
  }

  private static func isEvicted(_ status: URLUbiquitousItemDownloadingStatus?) -> Bool {
    guard let status else { return false }
    return status == .notDownloaded
  }

  private static func makeScannedFile(
    _ url: URL,
    rootURL: URL,
    libraryId: String,
    seriesFolder: String?,
    size: Int,
    mtime: Date?
  ) -> ScannedLinkedFile {
    let pathInFolder =
      seriesFolder.map { "\($0)/\(url.lastPathComponent)" } ?? url.lastPathComponent
    return ScannedLinkedFile(
      url: url,
      relativePath: "\(libraryId)/\(pathInFolder)",
      seriesFolder: seriesFolder,
      fileSize: Int64(size),
      fileMtime: mtime
    )
  }

  /// Extracts a volume/chapter sort number from common comic naming patterns
  /// (`Vol. 01`, `v02`, `#3`, `Chapter 04`, `05 - Title`, `Title 06`).
  static func numberSort(from fileName: String) -> Double? {
    let stem = (fileName as NSString).deletingPathExtension
    for regex in numberPatterns {
      guard let match = regex.firstMatch(in: stem, range: NSRange(stem.startIndex..., in: stem)),
        let range = Range(match.range(at: 1), in: stem),
        let value = Double(stem[range])
      else { continue }
      return value
    }
    return nil
  }
}
