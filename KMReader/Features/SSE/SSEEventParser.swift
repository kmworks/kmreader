//
// SSEEventParser.swift
//
//

import Foundation

/// Incremental WHATWG SSE wire parser over `URLSession.AsyncBytes`.
///
/// Splits UTF-8 bytes on LF, CRLF, or CR and emits an event at every blank
/// line. `AsyncBytes.lines` cannot be used here because it drops the blank
/// lines that delimit SSE events.
nonisolated struct SSEEventParser: Sendable {
  struct Event: Equatable, Sendable {
    let type: String
    let id: String?
    let data: String
  }

  private var lineBuffer: [UInt8] = []
  private var skipLF = false
  private var currentType: String?
  private var currentID: String?
  private var currentData: [String] = []

  /// Feeds one byte; returns a completed event when `byte` closes its blank-line delimiter.
  mutating func consume(_ byte: UInt8) -> Event? {
    if skipLF {
      skipLF = false
      if byte == 0x0A { return nil }
    }

    guard byte == 0x0A || byte == 0x0D else {
      lineBuffer.append(byte)
      return nil
    }

    skipLF = byte == 0x0D
    let line = String(decoding: lineBuffer, as: UTF8.self)
    lineBuffer.removeAll(keepingCapacity: true)
    return consumeLine(line)
  }

  private mutating func consumeLine(_ line: String) -> Event? {
    guard !line.isEmpty else {
      defer { resetFrame() }
      guard let currentType, !currentData.isEmpty else { return nil }
      return Event(
        type: currentType,
        id: currentID?.isEmpty == false ? currentID : nil,
        data: currentData.joined(separator: "\n")
      )
    }

    guard !line.hasPrefix(":") else { return nil }
    guard let (field, value) = Self.parseField(line) else { return nil }

    switch field {
    case "event":
      currentType = value
    case "id":
      currentID = value
    case "data":
      currentData.append(value)
    default:
      break
    }
    return nil
  }

  private mutating func resetFrame() {
    currentType = nil
    currentID = nil
    currentData = []
  }

  private static func parseField(_ line: String) -> (field: String, value: String)? {
    guard let separator = line.firstIndex(of: ":") else { return (line, "") }
    let field = String(line[..<separator])
    var value = line[line.index(after: separator)...]
    if value.hasPrefix(" ") {
      value = value.dropFirst()
    }
    return (field, String(value))
  }
}
