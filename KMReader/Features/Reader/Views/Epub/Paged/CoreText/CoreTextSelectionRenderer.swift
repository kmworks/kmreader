#if os(iOS) || os(macOS)
  import CoreGraphics
  import Foundation
  import YueduCoreText
  import YueduCoreTextTypography

  #if os(iOS)
    import UIKit
  #elseif os(macOS)
    import AppKit
  #endif

  /// Paints search and selection highlights underneath glyphs so the text keeps
  /// full contrast instead of being tinted by a translucent fill over it.
  @MainActor
  enum CoreTextSelectionRenderer {
    static func draw(
      _ displayList: DisplayList,
      in context: CGContext,
      bounds: CGRect,
      searchRange: NSRange?,
      selectionRange: NSRange?
    ) {
      guard searchRange != nil || selectionRange != nil else {
        displayList.draw(in: context)
        return
      }

      var surfaceItems: [DisplayItem] = []
      var textItems: [DisplayItem] = []
      for item in displayList.items {
        if case .text = item {
          textItems.append(item)
        } else {
          surfaceItems.append(item)
        }
      }
      DisplayList(items: surfaceItems).draw(in: context)

      if let searchRange {
        context.setFillColor(PlatformColor.systemYellow.withAlphaComponent(0.35).cgColor)
        for rect in displayList.selectionRects(for: searchRange) where rect.intersects(bounds) {
          context.fill(rect)
        }
      }
      if let selectionRange {
        context.setFillColor(PlatformColor.systemBlue.withAlphaComponent(0.28).cgColor)
        for rect in displayList.selectionRects(for: selectionRange) where rect.intersects(bounds) {
          context.fill(rect)
        }
      }

      DisplayList(items: textItems).draw(in: context)
    }
  }
#endif
