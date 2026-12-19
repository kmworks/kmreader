//
// ImageShareHelper.swift
//
//

import SwiftUI

#if os(iOS)
  import ImageIO
  import LinkPresentation
  import UIKit
  import UniformTypeIdentifiers

  // Custom activity item source to provide image preview in share sheet
  final class ImageActivityItemSource: NSObject, UIActivityItemSource {
    let image: UIImage
    let fileName: String?

    init(image: UIImage, fileName: String? = nil) {
      self.image = image
      self.fileName = fileName
      super.init()
    }

    func activityViewControllerPlaceholderItem(
      _ activityViewController: UIActivityViewController
    ) -> Any {
      return image
    }

    func activityViewController(
      _ activityViewController: UIActivityViewController,
      itemForActivityType activityType: UIActivity.ActivityType?
    ) -> Any? {
      return image
    }

    func activityViewControllerLinkMetadata(
      _ activityViewController: UIActivityViewController
    ) -> LPLinkMetadata? {
      let metadata = LPLinkMetadata()
      let displayName = fileName.map { ($0 as NSString).lastPathComponent } ?? String(localized: "Image")
      metadata.title = displayName
      metadata.imageProvider = NSItemProvider(object: image)
      return metadata
    }
  }

  enum ImageShareHelper {
    /// Formats the Photos library saves as-is; "Save Image" silently fails for others
    /// (e.g. WebP, AVIF, JPEG XL).
    nonisolated private static let photosCompatibleTypes: [UTType] = [
      .jpeg, .png, .heic, .heif, .gif, .tiff,
    ]

    nonisolated private static let logger = AppLogger(.reader)

    /// Shares a reader page as its original file, falling back to the given bitmap when
    /// the file is unavailable.
    static func sharePage(fileURL: URL?, fileName: String?, fallbackImage: UIImage?) async {
      if let fileURL {
        let prepared = await Task.detached(priority: .userInitiated) {
          preparePageFile(fileURL, fileName: fileName)
        }.value
        if let prepared {
          let item = PageFileActivityItemSource(
            fileURL: prepared.fileURL,
            compatibleFileURL: prepared.compatibleFileURL,
            title: prepared.fileURL.lastPathComponent
          )
          ShareHelper.share(items: [item]) {
            try? FileManager.default.removeItem(at: prepared.directory)
          }
          return
        }
      }
      guard let fallbackImage else { return }
      ShareHelper.share(items: [ImageActivityItemSource(image: fallbackImage, fileName: fileName)])
    }

    /// Copies the page under its original file name into a directory owned by this
    /// share and, for formats Photos rejects, writes a lossless PNG next to it.
    nonisolated private static func preparePageFile(
      _ sourceURL: URL, fileName: String?
    ) -> (directory: URL, fileURL: URL, compatibleFileURL: URL?)? {
      guard let source = CGImageSourceCreateWithURL(sourceURL as CFURL, nil),
        let typeIdentifier = CGImageSourceGetType(source) as String?,
        let type = UTType(typeIdentifier)
      else { return nil }

      let fileManager = FileManager.default
      let directory = fileManager.temporaryDirectory
        .appendingPathComponent("SharedPages", isDirectory: true)
        .appendingPathComponent(UUID().uuidString, isDirectory: true)

      let fileURL = directory.appendingPathComponent(sharedFileName(fileName, type: type))
      do {
        try fileManager.createDirectory(at: directory, withIntermediateDirectories: true)
        try fileManager.copyItem(at: sourceURL, to: fileURL)
      } catch {
        logger.error("Failed to prepare page file for sharing: \(error.localizedDescription)")
        try? fileManager.removeItem(at: directory)
        return nil
      }

      guard !photosCompatibleTypes.contains(where: { type.conforms(to: $0) }) else {
        return (directory, fileURL, nil)
      }
      let pngURL = fileURL.deletingPathExtension().appendingPathExtension("png")
      guard
        let destination = CGImageDestinationCreateWithURL(
          pngURL as CFURL, UTType.png.identifier as CFString, 1, nil)
      else { return (directory, fileURL, nil) }
      CGImageDestinationAddImageFromSource(destination, source, 0, nil)
      guard CGImageDestinationFinalize(destination) else {
        logger.error("Failed to transcode \(type.identifier) page to PNG for Photos")
        return (directory, fileURL, nil)
      }
      return (directory, fileURL, pngURL)
    }

    /// The page's archive file name with an extension matching its actual content.
    nonisolated private static func sharedFileName(_ fileName: String?, type: UTType) -> String {
      let name = fileName.map { ($0 as NSString).lastPathComponent }.flatMap { $0.isEmpty ? nil : $0 } ?? "page"
      let pathExtension = (name as NSString).pathExtension
      if let existingType = UTType(filenameExtension: pathExtension), existingType == type {
        return name
      }
      guard let preferredExtension = type.preferredFilenameExtension else { return name }
      let baseName =
        UTType(filenameExtension: pathExtension)?.conforms(to: .image) == true
        ? (name as NSString).deletingPathExtension : name
      return "\(baseName).\(preferredExtension)"
    }
  }

#elseif os(macOS)
  import AppKit

  enum ImageShareHelper {
    /// Shares a reader page; pages are re-encoded to PNG temp files, so any decodable
    /// format works.
    static func sharePage(fileURL: URL?, fileName: String?, fallbackImage: NSImage?) async {
      var image: NSImage?
      if let fileURL {
        image = await Task.detached(priority: .userInitiated) {
          NSImage(contentsOfFile: fileURL.path)
        }.value
      }
      guard let image = image ?? fallbackImage else { return }
      await shareMultiple(images: [image], fileNames: fileName.map { [$0] } ?? [])
    }

    @MainActor
    private static func shareMultiple(images: [NSImage], fileNames: [String]) async {
      var items: [Any] = []
      for (index, image) in images.enumerated() {
        let name = index < fileNames.count ? fileNames[index] : nil
        // Full-resolution pages make the TIFF→PNG encode expensive; keep it
        // off the main actor.
        let fileURL = await Task.detached(priority: .userInitiated) {
          createTempImageFile(image: image, fileName: name)
        }.value
        items.append(fileURL ?? image)
      }
      ShareHelper.share(items: items)
    }

    nonisolated private static func createTempImageFile(image: NSImage, fileName: String?) -> URL? {
      guard let tiffData = image.tiffRepresentation,
        let bitmap = NSBitmapImageRep(data: tiffData),
        let pngData = bitmap.representation(using: .png, properties: [:])
      else { return nil }

      let tempDir = FileManager.default.temporaryDirectory
      let baseName = fileName.map { ($0 as NSString).lastPathComponent } ?? "shared_image_\(UUID().uuidString)"
      let fileURL = tempDir.appendingPathComponent(baseName).appendingPathExtension("png")

      do {
        try pngData.write(to: fileURL)
        return fileURL
      } catch {
        print("Failed to write temporary image for sharing: \(error)")
        return nil
      }
    }
  }
#endif
