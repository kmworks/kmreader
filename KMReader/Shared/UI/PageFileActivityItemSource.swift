//
// PageFileActivityItemSource.swift
//
//

#if os(iOS)
  import LinkPresentation
  import UIKit

  /// Shares the original page file. "Save Image" is the one exception when the original
  /// format is one Photos silently rejects (e.g. WebP): that activity gets the PNG copy.
  final class PageFileActivityItemSource: NSObject, UIActivityItemSource {
    private let fileURL: URL
    private let photosFileURL: URL?
    private let title: String

    init(fileURL: URL, photosFileURL: URL?, title: String) {
      self.fileURL = fileURL
      self.photosFileURL = photosFileURL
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
      if activityType == .saveToCameraRoll, let photosFileURL {
        return photosFileURL
      }
      return fileURL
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
