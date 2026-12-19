//
// PageFileActivityItemSource.swift
//
//

#if os(iOS)
  import LinkPresentation
  import UIKit

  /// Shares the original page file. When its format is one Photos silently rejects
  /// (e.g. WebP), system activities that consume an image rather than a file get the
  /// PNG copy instead; Save to Files, AirDrop and extensions keep the original.
  final class PageFileActivityItemSource: NSObject, UIActivityItemSource {
    private let fileURL: URL
    private let compatibleFileURL: URL?
    private let title: String

    private static let imageConsumingActivities: Set<UIActivity.ActivityType> = [
      .saveToCameraRoll, .message, .assignToContact, .print,
    ]

    init(fileURL: URL, compatibleFileURL: URL?, title: String) {
      self.fileURL = fileURL
      self.compatibleFileURL = compatibleFileURL
      self.title = title
      super.init()
    }

    func activityViewControllerPlaceholderItem(
      _ activityViewController: UIActivityViewController
    ) -> Any {
      fileURL
    }

    func activityViewController(
      _ activityViewController: UIActivityViewController,
      itemForActivityType activityType: UIActivity.ActivityType?
    ) -> Any? {
      let imageFileURL = compatibleFileURL ?? fileURL
      // The pasteboard outlives the share, whose temp files are removed on dismissal,
      // so copy the image itself rather than a file reference.
      if activityType == .copyToPasteboard {
        return (try? Data(contentsOf: imageFileURL)).flatMap(UIImage.init(data:)) ?? imageFileURL
      }
      guard let activityType, Self.imageConsumingActivities.contains(activityType) else {
        return fileURL
      }
      return imageFileURL
    }

    func activityViewControllerLinkMetadata(
      _ activityViewController: UIActivityViewController
    ) -> LPLinkMetadata? {
      let metadata = LPLinkMetadata()
      metadata.title = title
      metadata.imageProvider = NSItemProvider(contentsOf: fileURL)
      return metadata
    }
  }
#endif
