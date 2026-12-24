//
// ReaderPencilAction.swift
//
//

import Foundation

/// Actions that can be triggered by Apple Pencil gestures while reading.
enum ReaderPencilAction: String, CaseIterable, Identifiable, Sendable {
  case off
  case nextPage
  case previousPage
  case toggleControls
  case showTableOfContents
  case showPageJump

  nonisolated var id: String { rawValue }

  nonisolated var displayName: String {
    switch self {
    case .off: return String(localized: "reader.pencilAction.off")
    case .nextPage: return String(localized: "reader.pencilAction.nextPage")
    case .previousPage: return String(localized: "reader.pencilAction.previousPage")
    case .toggleControls: return String(localized: "reader.pencilAction.toggleControls")
    case .showTableOfContents: return String(localized: "reader.pencilAction.showTableOfContents")
    case .showPageJump: return String(localized: "reader.pencilAction.showPageJump")
    }
  }
}
