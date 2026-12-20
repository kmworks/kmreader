import Foundation

nonisolated struct HayaiTokenizer: Sendable {
  private static let specialTokens: Set<String> = [
    "[PAD]", "[UNK]", "[BOS]", "[EOS]", "<pad>", "<bos>", "<eos>", "<unk>",
  ]

  private let tokenBytes: [[UInt8]?]

  init(url: URL) throws {
    let content = try String(contentsOf: url, encoding: .utf8)
    let decoder = Self.byteLevelDecoder()
    tokenBytes = content.components(separatedBy: "\n").map { token in
      guard !Self.specialTokens.contains(token) else { return nil }
      var bytes: [UInt8] = []
      bytes.reserveCapacity(token.unicodeScalars.count)
      for scalar in token.unicodeScalars {
        guard let byte = decoder[scalar] else { return nil }
        bytes.append(byte)
      }
      return bytes
    }
  }

  func decode(_ ids: [Int]) -> String {
    var bytes: [UInt8] = []
    for id in ids {
      guard tokenBytes.indices.contains(id), let token = tokenBytes[id] else { continue }
      bytes.append(contentsOf: token)
    }
    return String(decoding: bytes, as: UTF8.self)
  }

  // GPT-2 byte-level alphabet: printable Latin-1 scalars map to themselves,
  // every other byte maps to U+0100... in ascending byte order.
  private static func byteLevelDecoder() -> [UnicodeScalar: UInt8] {
    var direct: [Int] = []
    direct.append(contentsOf: Int(UInt8(ascii: "!"))...Int(UInt8(ascii: "~")))
    direct.append(contentsOf: 0xA1...0xAC)
    direct.append(contentsOf: 0xAE...0xFF)
    let directSet = Set(direct)
    var table: [UnicodeScalar: UInt8] = [:]
    table.reserveCapacity(256)
    for byte in direct {
      if let scalar = UnicodeScalar(byte) {
        table[scalar] = UInt8(byte)
      }
    }
    var next = 0
    for byte in 0...255 where !directSet.contains(byte) {
      if let scalar = UnicodeScalar(256 + next) {
        table[scalar] = UInt8(byte)
      }
      next += 1
    }
    return table
  }
}
