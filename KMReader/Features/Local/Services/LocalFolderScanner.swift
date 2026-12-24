//
// LocalFolderScanner.swift
//
//

import Foundation

/// Scans a linked folder library in place: root files become oneshots and
/// first-level subfolders become multi-book series.
nonisolated enum LocalFolderScanner {
  static let supportedExtensions: Set<String> = ["cbz", "cbr", "zip", "rar", "pdf", "epub"]

  private static let bracketGroup = #"(?:\([^)]*\)|\[[^\]]*\])"#

  private static let numberPatterns: [NSRegularExpression] = {
    let outsideBrackets = #"(?![^(\[]*[)\]])"#
    let patterns = [
      // An issue or chapter outranks its volume: `v2011 #3`, `Vol.1 Ch.4`, `v01 c005`
      #"(?i)(?:#|\bc(?:h(?:apter)?)?\.?)\s*(\d+(?:\.\d+)?)\b"# + outsideBrackets,
      // `Vol. 01`, `v02`, `Title (Ch. 3)`
      #"(?i)(?:#|\b(?:vol(?:ume)?\.?|v\.?|ch(?:apter)?\.?))\s*(\d+(?:\.\d+)?)\b"#,
      // `04 - Title`, `05. Title`, `Title 06`
      #"(?:^|\s|-)(\d+(?:\.\d+)?)(?:\.?\s|$|-)"#,
      // `第07巻`, `T08`
      #"(\d+(?:\.\d+)?)"# + outsideBrackets,
      // `Title (9)`
      #"[(\[](\d{1,3})[)\]]"#,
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
    /// True when a subfolder or entry could not be read (including broken
    /// symlinks); readable books are still indexed, but pruning is skipped.
    let hasUnreadableEntries: Bool
  }

  @concurrent
  static func scan(rootURL: URL, libraryId: String, oneshotsDirectory: String? = nil) async throws
    -> FolderScanResult
  {
    var result: FolderScanResult?
    var accessorError: Error?
    var coordinatedError: NSError?
    NSFileCoordinator().coordinate(
      readingItemAt: rootURL,
      options: [.withoutChanges],
      error: &coordinatedError
    ) { coordinatedRoot in
      do {
        result = try scanDirectory(
          coordinatedRoot, libraryId: libraryId, oneshotsDirectory: oneshotsDirectory)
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

  /// Matches Komga's `FileSystemScanner`: any directory whose full path
  /// contains `oneshotsDirectory` (case-insensitive) turns its books into
  /// oneshots; a leading `/` anchors the match to the start of a folder name.
  static func isOneshotsDirectory(_ directory: URL, matching pattern: String?) -> Bool {
    guard let trimmed = pattern?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty
    else { return false }
    return directory.path.range(of: trimmed, options: .caseInsensitive) != nil
  }

  private static func scanDirectory(
    _ directory: URL,
    libraryId: String,
    oneshotsDirectory: String?
  ) throws -> FolderScanResult {
    let fileManager = FileManager.default
    // Root listing errors abort the scan; unreadable subfolders or broken
    // symlinks set `hasUnreadableEntries` (blocking pruning) while still
    // indexing the rest of the library.
    let entries = try fileManager.contentsOfDirectory(
      at: directory,
      includingPropertiesForKeys: [
        .isRegularFileKey, .isDirectoryKey, .isSymbolicLinkKey, .fileSizeKey,
        .contentModificationDateKey,
      ],
      options: []
    )

    var scanned: [ScannedLinkedFile] = []
    var subfolders: [URL] = []
    var hasUnreadableEntries = false

    for entry in entries {
      let name = entry.lastPathComponent
      if name == ".DS_Store" || name == "__MACOSX" {
        continue
      }
      // iCloud `.icloud` placeholders are handled per-file by
      // `originalOrPlaceholderExists(at:)` so Optimize Storage does not
      // permanently disable pruning.
      if name.hasPrefix(".") { continue }

      do {
        let values = try entry.resourceValues(forKeys: [
          .isRegularFileKey, .isDirectoryKey, .isSymbolicLinkKey, .fileSizeKey,
          .contentModificationDateKey,
        ])

        if values.isSymbolicLink == true {
          var isDir: ObjCBool = false
          guard FileManager.default.fileExists(atPath: entry.path, isDirectory: &isDir) else {
            hasUnreadableEntries = true
            continue
          }
          if isDir.boolValue {
            subfolders.append(entry)
          } else if supportedExtensions.contains(entry.pathExtension.lowercased()) {
            // Symlink metadata reports the link's own size/mtime; read the target's.
            let targetValues = try? entry.resolvingSymlinksInPath().resourceValues(
              forKeys: [.fileSizeKey, .contentModificationDateKey])
            scanned.append(
              makeScannedFile(
                entry, libraryId: libraryId, pathInFolder: name, seriesFolder: nil,
                size: targetValues?.fileSize ?? 0,
                mtime: targetValues?.contentModificationDate ?? values.contentModificationDate)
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
              entry, libraryId: libraryId, pathInFolder: name, seriesFolder: nil,
              size: values.fileSize ?? 0, mtime: values.contentModificationDate)
          )
        }
      } catch {
        hasUnreadableEntries = true
      }
    }

    for subfolder in subfolders {
      let folderName = subfolder.lastPathComponent
      let seriesFolder = isOneshotsDirectory(subfolder, matching: oneshotsDirectory) ? nil : folderName
      do {
        let children = try fileManager.contentsOfDirectory(
          at: subfolder,
          includingPropertiesForKeys: [
            .isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey, .contentModificationDateKey,
          ],
          options: []
        )
        for child in children {
          let childName = child.lastPathComponent
          if childName == ".DS_Store" || childName.hasPrefix(".") {
            continue
          }
          do {
            let values = try child.resourceValues(forKeys: [
              .isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey, .contentModificationDateKey,
            ])
            if values.isSymbolicLink == true {
              var isDir: ObjCBool = false
              guard FileManager.default.fileExists(atPath: child.path, isDirectory: &isDir) else {
                hasUnreadableEntries = true
                continue
              }
              // A symlink to a directory (even named `X.epub`) is not a book file.
              guard !isDir.boolValue else { continue }
            }
            guard values.isRegularFile == true || values.isSymbolicLink == true,
              supportedExtensions.contains(child.pathExtension.lowercased())
            else { continue }
            let targetValues =
              values.isSymbolicLink == true
              ? try? child.resolvingSymlinksInPath().resourceValues(
                forKeys: [.fileSizeKey, .contentModificationDateKey])
              : nil
            scanned.append(
              makeScannedFile(
                child, libraryId: libraryId, pathInFolder: "\(folderName)/\(childName)",
                seriesFolder: seriesFolder,
                size: targetValues?.fileSize ?? values.fileSize ?? 0,
                mtime: targetValues?.contentModificationDate ?? values.contentModificationDate)
            )
          } catch {
            hasUnreadableEntries = true
          }
        }
      } catch {
        hasUnreadableEntries = true
      }
    }

    return FolderScanResult(files: scanned, hasUnreadableEntries: hasUnreadableEntries)
  }

  private static func makeScannedFile(
    _ url: URL,
    libraryId: String,
    pathInFolder: String,
    seriesFolder: String?,
    size: Int,
    mtime: Date?
  ) -> ScannedLinkedFile {
    return ScannedLinkedFile(
      url: url,
      relativePath: "\(libraryId)/\(pathInFolder)",
      seriesFolder: seriesFolder,
      fileSize: Int64(size),
      fileMtime: mtime
    )
  }

  /// Extracts a volume/chapter sort number from common comic naming patterns.
  /// Digits in the series title only count when the name has no other number.
  static func numberSort(from fileName: String, seriesFolder: String?) -> Double? {
    let name = replacingUnderscores(in: (fileName as NSString).deletingPathExtension)
    guard let seriesFolder, let title = titleRange(of: seriesFolder, in: name) else {
      return firstNumber(in: name)
    }
    return firstNumber(in: String(name[title.upperBound...])) ?? firstNumber(in: name)
  }

  private static func firstNumber(in name: String) -> Double? {
    for regex in numberPatterns {
      guard let match = regex.firstMatch(in: name, range: NSRange(name.startIndex..., in: name)),
        let range = Range(match.range(at: 1), in: name),
        let value = Double(name[range])
      else { continue }
      return value
    }
    return nil
  }

  /// Finds the folder's title at the start of a name, after any `[Group]` tags.
  private static func titleRange(of seriesFolder: String, in name: String) -> Range<String.Index>? {
    let title = replacingUnderscores(in: seriesFolder)
      .replacingOccurrences(of: bracketGroup, with: "", options: .regularExpression)
      .trimmingCharacters(in: .whitespaces)
    guard !title.isEmpty else { return nil }
    let escapedTitle = NSRegularExpression.escapedPattern(for: title)
    return name.range(
      of: #"^(?:\s|\#(bracketGroup))*\#(escapedTitle)(?!\.?\d)"#,
      options: [.regularExpression, .caseInsensitive])
  }

  private static func replacingUnderscores(in name: String) -> String {
    name.replacingOccurrences(of: "_", with: " ")
  }
}
