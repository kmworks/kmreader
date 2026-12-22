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

  /// Reads what the encoder writes. The system's ISO 8601 strategy rejects fractional
  /// seconds before OS 26, and stored or server positions may also carry whole seconds.
  static func makeDecoder() -> JSONDecoder {
    let decoder = JSONDecoder()
    decoder.dateDecodingStrategy = .custom { decoder in
      let container = try decoder.singleValueContainer()
      let value = try container.decode(String.self)
      guard let date = iso8601Date(from: value) else {
        throw DecodingError.dataCorruptedError(
          in: container, debugDescription: "Expected date string to be ISO8601-formatted: \(value)")
      }
      return date
    }
    return decoder
  }

  private static func iso8601String(from date: Date) -> String {
    makeFormatter([.withInternetDateTime, .withFractionalSeconds]).string(from: date)
  }

  private static func iso8601Date(from value: String) -> Date? {
    makeFormatter([.withInternetDateTime, .withFractionalSeconds]).date(from: value)
      ?? makeFormatter([.withInternetDateTime]).date(from: value)
  }

  private static func makeFormatter(_ options: ISO8601DateFormatter.Options) -> ISO8601DateFormatter {
    let formatter = ISO8601DateFormatter()
    formatter.formatOptions = options
    return formatter
  }
}
