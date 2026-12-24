//
// ReadingDirection.swift
//
//

import Foundation
import SwiftUI

enum ReadingDirection: String, CaseIterable, Hashable, Codable, Sendable {
  case ltr = "LEFT_TO_RIGHT"
  case rtl = "RIGHT_TO_LEFT"
  case vertical = "VERTICAL"
  case webtoon = "WEBTOON"

  /// Reading directions available in PDF reader.
  static var pdfAvailableCases: [ReadingDirection] {
    [.ltr, .rtl, .vertical]
  }

  /// Get available reading directions for current platform
  static var availableCases: [ReadingDirection] {
    #if os(iOS) || os(macOS)
      return allCases
    #else
      // Webtoon requires iOS/iPadOS/macOS (not watchOS or tvOS)
      return [.ltr, .rtl, .vertical]
    #endif
  }

  /// Check if this reading direction is supported on current platform
  var isSupported: Bool {
    #if os(iOS) || os(macOS)
      return true
    #else
      // Webtoon requires iOS/iPadOS/macOS (not watchOS or tvOS)
      return self != .webtoon
    #endif
  }

  static func fromString(_ direction: String?) -> ReadingDirection {
    fromAPIValue(direction) ?? .ltr
  }

  static func fromAPIValue(_ direction: String?) -> ReadingDirection? {
    guard let direction else { return nil }
    return ReadingDirection(rawValue: direction.uppercased())
  }

  var displayName: String {
    switch self {
    case .ltr:
      return String(localized: "reading_direction.ltr", defaultValue: "Left to Right")
    case .rtl:
      return String(localized: "reading_direction.rtl", defaultValue: "Right to Left")
    case .vertical:
      return String(localized: "reading_direction.vertical", defaultValue: "Vertical")
    case .webtoon:
      return String(localized: "reading_direction.webtoon", defaultValue: "Webtoon")
    }
  }

  var icon: String {
    switch self {
    case .ltr:
      return "rectangle.trailinghalf.inset.filled.arrow.trailing"
    case .rtl:
      return "rectangle.leadinghalf.inset.filled.arrow.leading"
    case .vertical:
      return "arrow.up.arrow.down.square"
    case .webtoon:
      return "arrow.up.and.down.square"
    }
  }

  /// Check if the given translation represents a forward swipe (toward next page/book)
  func isForwardSwipe(_ translation: CGFloat) -> Bool {
    self == .rtl ? translation > 0 : translation < 0
  }

  /// Check if the given translation represents a backward swipe (toward previous page)
  func isBackwardSwipe(_ translation: CGFloat) -> Bool {
    self == .rtl ? translation < 0 : translation > 0
  }
}
