#if os(iOS)
  import Photos
  import UIKit

  /// Saves an in-archive EPUB image into the device photo library.
  ///
  /// The bytes are copied untouched from the resource file the page was painted
  /// from, so a downloaded book saves offline. The add-only authorization is
  /// requested at the moment of saving, and `NSPhotoLibraryAddUsageDescription`
  /// already exists in InfoPlist.xcstrings.
  nonisolated enum EpubImageSaver {
    enum SaveError: LocalizedError {
      case permissionDenied
      case unsupported

      var errorDescription: String? {
        switch self {
        case .permissionDenied:
          String(localized: "Photo library access is needed to save images")
        case .unsupported:
          String(localized: "Couldn't save the image")
        }
      }
    }

    static func saveToPhotos(_ target: EpubImageTarget) async throws {
      let status = await PHPhotoLibrary.requestAuthorization(for: .addOnly)
      guard status == .authorized || status == .limited else {
        throw SaveError.permissionDenied
      }

      let data = try Data(contentsOf: target.fileURL)
      let temporaryURL = FileManager.default.temporaryDirectory
        .appendingPathComponent(UUID().uuidString, isDirectory: false)
        .appendingPathExtension(target.fileURL.pathExtension)
      try data.write(to: temporaryURL, options: .atomic)
      defer { try? FileManager.default.removeItem(at: temporaryURL) }

      do {
        try await PHPhotoLibrary.shared().performChanges {
          PHAssetChangeRequest.creationRequestForAssetFromImage(atFileURL: temporaryURL)
        }
      } catch {
        // Photos only accepts formats it can ingest as an asset; a vector plate
        // (SVG) or an uncommon container fails here even though the bytes are fine.
        AppLogger(.reader).error(
          "Photos rejected EPUB image \(target.href): \(error.localizedDescription)")
        throw SaveError.unsupported
      }
    }
  }
#endif
