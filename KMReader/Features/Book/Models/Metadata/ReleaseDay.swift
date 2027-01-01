//
// ReleaseDay.swift
//
//

import Foundation

/// Converts a release date between the server's `yyyy-MM-dd` and the `Date` a
/// date picker edits. A release date is a calendar day without a time zone, so
/// both directions use the device's time zone, like the picker does.
enum ReleaseDay {
  static func date(from value: String) -> Date? {
    let parts = value.split(separator: "-").compactMap { Int($0) }
    guard parts.count == 3 else { return nil }
    // Noon exists on every day in every time zone; midnight does not.
    let components = DateComponents(year: parts[0], month: parts[1], day: parts[2], hour: 12)
    let calendar = Calendar(identifier: .gregorian)
    guard components.isValidDate(in: calendar) else { return nil }
    return calendar.date(from: components)
  }

  static func string(from date: Date) -> String {
    let parts = Calendar(identifier: .gregorian).dateComponents([.year, .month, .day], from: date)
    return String(format: "%04d-%02d-%02d", parts.year ?? 0, parts.month ?? 0, parts.day ?? 0)
  }
}
