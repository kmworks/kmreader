//
// CustomFontImporter.swift
//
//

import CoreText
import Foundation

/// Shared import pipeline for local .ttf/.otf files (Files picker and server
/// fonts): reads the CoreText full name, checks for duplicates before touching
/// CustomFonts, then copies the file and persists the CustomFont record in GRDB.
nonisolated enum CustomFontImporter {
  struct ImportedFont: Sendable {
    let name: String
    let fileName: String
    let fileSize: Int64
  }

  static func importFont(
    from sourceURL: URL,
    destinationFileName: String
  ) async throws -> ImportedFont {
    let sanitizedName = (destinationFileName as NSString).lastPathComponent
    guard !sanitizedName.isEmpty, sanitizedName != ".", sanitizedName != ".." else {
      throw AppErrorType.operationFailed(message: "Invalid font file name")
    }

    let attributes = try FileManager.default.attributesOfItem(atPath: sourceURL.path)
    let fileSize = (attributes[.size] as? NSNumber)?.int64Value ?? 0

    // Inspect and deduplicate before writing into CustomFonts so a duplicate or
    // failed import never overwrites or deletes an existing font's file.
    let fontName = try registerAndReadFullName(at: sourceURL)
    let database = try await DatabaseOperator.database()
    let existingFonts = try await database.fetchCustomFontDisplayItems()
    if existingFonts.contains(where: { $0.name == fontName }) {
      throw AppErrorType.operationFailed(message: String(localized: "Font already added"))
    }

    var storedFileName = sanitizedName
    if existingFonts.contains(where: { $0.fileName == storedFileName }) {
      let nsName = sanitizedName as NSString
      let stem = nsName.deletingPathExtension
      let ext = nsName.pathExtension
      storedFileName =
        ext.isEmpty
        ? "\(stem)-\(UUID().uuidString.prefix(8))"
        : "\(stem)-\(UUID().uuidString.prefix(8)).\(ext)"
    }

    let relativePath = try FontFileManager.copyFont(from: sourceURL, fileName: storedFileName)
    do {
      try await database.createCustomFont(
        name: fontName,
        path: relativePath,
        fileName: storedFileName,
        fileSize: fileSize
      )
      return ImportedFont(name: fontName, fileName: storedFileName, fileSize: fileSize)
    } catch {
      FontFileManager.deleteFont(at: relativePath)
      throw error
    }
  }

  private static func registerAndReadFullName(at fileURL: URL) throws -> String {
    guard let fontDataProvider = CGDataProvider(url: fileURL as CFURL),
      let cgFont = CGFont(fontDataProvider)
    else {
      throw AppErrorType.operationFailed(message: "Failed to load font file")
    }

    var registrationError: Unmanaged<CFError>?
    if !CTFontManagerRegisterGraphicsFont(cgFont, &registrationError),
      let error = registrationError?.takeRetainedValue()
    {
      let description = CFErrorCopyDescription(error) as String
      if !description.contains("already registered") {
        throw AppErrorType.operationFailed(message: "Failed to register font: \(description)")
      }
    }
    defer { CTFontManagerUnregisterGraphicsFont(cgFont, nil) }

    let ctFont = CTFontCreateWithGraphicsFont(cgFont, 12, nil, nil)
    return CTFontCopyFullName(ctFont) as String
  }
}
