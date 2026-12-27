//
// ReaderPositionAnchor.swift
//

import Foundation

struct ReaderPositionAnchor: Equatable {
  let action: ReaderNavigationAction?
  let item: ReaderViewItem?
  let focusedPageID: ReaderPageID?
  /// Split side to prefer when `item` no longer resolves exactly after a
  /// rebuild, e.g. a wide page merged into `.both` across a rotation. Carried
  /// with the anchor so adapters resolve against the same committed side;
  /// never `.both`.
  let preferredSplitPart: ReaderSplitPart?

  func withAction(_ action: ReaderNavigationAction?) -> Self {
    Self(action: action, item: item, focusedPageID: focusedPageID, preferredSplitPart: preferredSplitPart)
  }

  init(
    action: ReaderNavigationAction? = nil,
    item: ReaderViewItem?,
    focusedPageID: ReaderPageID?,
    preferredSplitPart: ReaderSplitPart? = nil
  ) {
    self.action = action
    self.item = item
    self.focusedPageID = focusedPageID
    self.preferredSplitPart = preferredSplitPart
  }
}
