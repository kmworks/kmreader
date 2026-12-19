//
// ShareHelper.swift
//
//

import SwiftUI

#if os(iOS)
  import UIKit

  /// Presents the system share sheet over the top-most controller.
  enum ShareHelper {
    /// `onDismiss` runs once the sheet is done with `items` (or immediately when it
    /// cannot be presented), so callers can release resources such as temp files.
    static func share(items: [Any], onDismiss: (() -> Void)? = nil) {
      guard let windowScene = UIApplication.shared.connectedScenes.first as? UIWindowScene,
        let rootVC = windowScene.windows.first?.rootViewController
      else {
        onDismiss?()
        return
      }

      var topVC = rootVC
      while let presented = topVC.presentedViewController {
        topVC = presented
      }

      let activityVC = UIActivityViewController(activityItems: items, applicationActivities: nil)
      if let onDismiss {
        activityVC.completionWithItemsHandler = { _, _, _, _ in onDismiss() }
      }
      if let popover = activityVC.popoverPresentationController {
        popover.sourceView = topVC.view
        popover.sourceRect = CGRect(
          x: topVC.view.bounds.midX, y: topVC.view.bounds.midY, width: 0, height: 0)
        popover.permittedArrowDirections = []
      }
      topVC.present(activityVC, animated: true)
    }
  }
#elseif os(macOS)
  import AppKit

  enum ShareHelper {
    static func share(items: [Any]) {
      guard let contentView = NSApp.keyWindow?.contentView else { return }
      let picker = NSSharingServicePicker(items: items)
      let rect = CGRect(x: contentView.bounds.midX, y: contentView.bounds.midY, width: 1, height: 1)
      picker.show(relativeTo: rect, of: contentView, preferredEdge: .minY)
    }
  }
#endif
