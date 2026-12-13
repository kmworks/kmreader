//
// R2ProgressionCodec.swift
//
//

import Foundation

nonisolated enum R2ProgressionCodec {
  /// Preserves sub-second precision because Komga requires each progression's
  /// modified timestamp to be strictly after the stored one.
  static func makeEncoder() -> JSONEncoder {
    let encoder = JSONEncoder()
    encoder.dateEncodingStrategy = .custom { date, encoder in
      var container = encoder.singleValueContainer()
      try container.encode(iso8601String(from: date))
    }
    return encoder
  }

  private static func iso8601String(from date: Date) -> String {
    let formatter = ISO8601DateFormatter()
    formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
    return formatter.string(from: date)
  }
}
