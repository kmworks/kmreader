import Compression
import Foundation

/// Unpacks WOFF 1.0 and WOFF 2.0 web fonts into plain SFNT (TrueType/OpenType)
/// data that `CGFont` can load. WOFF 2.0 transformed `glyf`/`loca`/`hmtx`
/// tables are rebuilt per the WOFF2 specification.
nonisolated enum EpubWebFontUnpacker {
  static let maximumFontBytes = 64 * 1024 * 1024

  /// WOFF2 known table tags indexed by their 6-bit directory code.
  private static let knownTags: [[UInt8]] = [
    "cmap", "head", "hhea", "hmtx", "maxp", "name", "OS/2", "post", "cvt ", "fpgm",
    "glyf", "loca", "prep", "CFF ", "VORG", "EBDT", "EBLC", "gasp", "hdmx", "kern",
    "LTSH", "PCLT", "VDMX", "vhea", "vmtx", "BASE", "GDEF", "GPOS", "GSUB", "EBSC",
    "JSTF", "MATH", "CBDT", "CBLC", "COLR", "CPAL", "SVG ", "sbix", "acnt", "avar",
    "bdat", "bloc", "bsln", "cvar", "fdsc", "feat", "fmtx", "fvar", "gvar", "hsty",
    "just", "lcar", "mort", "morx", "opbd", "prop", "trak", "Zapf", "Silf", "Glat",
    "Gloc", "Feat", "Sill",
  ].map { Array($0.utf8) }

  /// Returns plain SFNT bytes for a TrueType/OpenType, WOFF, or WOFF2 font.
  static func sfntData(from data: Data) -> Data? {
    guard data.count >= 4, data.count <= maximumFontBytes else { return nil }
    let bytes = [UInt8](data)
    switch Array(bytes[0..<4]) {
    case [0x00, 0x01, 0x00, 0x00], Array("OTTO".utf8), Array("true".utf8):
      return data
    case Array("wOFF".utf8):
      return unpackWOFF(bytes)
    case Array("wOF2".utf8):
      return unpackWOFF2(bytes)
    default:
      return nil
    }
  }

  // MARK: - WOFF 1.0

  private static func unpackWOFF(_ data: [UInt8]) -> Data? {
    var reader = ByteReader(data)
    guard reader.skip(4),
      let flavor = reader.u32(),
      reader.skip(4),
      let tableCount = reader.u16(),
      reader.skip(2),
      let totalSfntSize = reader.int(),
      totalSfntSize <= maximumFontBytes,
      reader.skip(24)
    else { return nil }

    var tables: [(tag: [UInt8], bytes: [UInt8])] = []
    tables.reserveCapacity(Int(tableCount))
    var total = 0
    for _ in 0..<tableCount {
      guard let tag = reader.bytes(4),
        let offset = reader.int(),
        let packedLength = reader.int(),
        let originalLength = reader.int(),
        reader.skip(4),
        let sum = boundedSum(total, originalLength),
        sum <= totalSfntSize
      else { return nil }
      total = sum
      guard let stored = reader.slice(at: offset, count: packedLength) else { return nil }
      let table: [UInt8]
      if packedLength == originalLength {
        table = stored
      } else if packedLength < originalLength, originalLength <= maximumFontBytes {
        guard let inflated = inflateZlib(stored, expectedLength: originalLength) else { return nil }
        table = inflated
      } else {
        return nil
      }
      tables.append((tag, table))
    }
    return assemble(flavor: flavor, tables: tables)
  }

  /// WOFF 1.0 wraps raw DEFLATE in a zlib stream (RFC 1950 header + Adler-32);
  /// Apple's `COMPRESSION_ZLIB` decodes raw DEFLATE.
  private static func inflateZlib(_ data: [UInt8], expectedLength: Int) -> [UInt8]? {
    guard data.count >= 6 else { return nil }
    let cmf = Int(data[0])
    let flg = Int(data[1])
    guard (cmf & 0x0F) == 8, ((cmf << 8) | flg) % 31 == 0, (flg & 0x20) == 0 else { return nil }
    let deflate = Array(data[2..<(data.count - 4)])
    return decode(deflate, expectedLength: expectedLength, algorithm: COMPRESSION_ZLIB)
  }

  // MARK: - WOFF 2.0

  private struct WOFF2Entry {
    let tag: [UInt8]
    let length: Int
    let transformed: Bool
  }

  private static func unpackWOFF2(_ data: [UInt8]) -> Data? {
    var reader = ByteReader(data)
    guard reader.skip(4),
      let flavor = reader.u32(),
      flavor != 0x7474_6366,  // "ttcf" collections are not unpacked
      reader.skip(4),
      let tableCount = reader.u16(),
      reader.skip(2),
      let totalSfntSize = reader.int(),
      totalSfntSize <= maximumFontBytes,
      let compressedSize = reader.int(),
      reader.skip(24)
    else { return nil }

    var entries: [WOFF2Entry] = []
    entries.reserveCapacity(Int(tableCount))
    var totalUnpacked = 0
    for _ in 0..<tableCount {
      guard let flags = reader.u8(),
        let tag = tag(for: flags, reader: &reader),
        let originalLength = reader.base128()
      else { return nil }
      let version = flags >> 6
      let isGlyfOrLoca = tag == Array("glyf".utf8) || tag == Array("loca".utf8)
      let transformed = isGlyfOrLoca ? version != 3 : version != 0
      let length: Int
      if transformed {
        guard let transformedLength = reader.base128() else { return nil }
        length = transformedLength
      } else {
        length = originalLength
      }
      guard let sum = boundedSum(totalUnpacked, length) else { return nil }
      totalUnpacked = sum
      entries.append(WOFF2Entry(tag: tag, length: length, transformed: transformed))
    }

    guard let compressed = reader.bytes(compressedSize),
      let stream = decode(compressed, expectedLength: totalUnpacked, algorithm: COMPRESSION_BROTLI)
    else { return nil }

    var parts: [[UInt8]] = []
    parts.reserveCapacity(entries.count)
    var offset = 0
    for entry in entries {
      guard offset + entry.length <= stream.count else { return nil }
      parts.append(Array(stream[offset..<(offset + entry.length)]))
      offset += entry.length
    }

    func untransformedPart(_ name: String) -> [UInt8]? {
      let tag = Array(name.utf8)
      guard let index = entries.firstIndex(where: { $0.tag == tag && !$0.transformed }) else { return nil }
      return parts[index]
    }

    let rebuiltGlyphs: RebuiltGlyphs?
    if let glyfIndex = entries.firstIndex(where: { $0.tag == Array("glyf".utf8) && $0.transformed }) {
      guard let rebuilt = rebuildGlyf(parts[glyfIndex]) else { return nil }
      rebuiltGlyphs = rebuilt
    } else {
      rebuiltGlyphs = nil
    }

    var tables: [(tag: [UInt8], bytes: [UInt8])] = []
    tables.reserveCapacity(entries.count)
    for (entry, part) in zip(entries, parts) {
      let bytes: [UInt8]
      if !entry.transformed {
        bytes = part
      } else if entry.tag == Array("glyf".utf8), let rebuiltGlyphs {
        bytes = rebuiltGlyphs.glyf
      } else if entry.tag == Array("loca".utf8), let rebuiltGlyphs {
        bytes = rebuiltGlyphs.loca
      } else if entry.tag == Array("hmtx".utf8), let rebuiltGlyphs {
        guard let hhea = untransformedPart("hhea"), hhea.count >= 36 else { return nil }
        let metricCount = Int((UInt16(hhea[34]) << 8) | UInt16(hhea[35]))
        guard let hmtx = rebuildHmtx(part, metricCount: metricCount, xMins: rebuiltGlyphs.xMins) else {
          return nil
        }
        bytes = hmtx
      } else {
        return nil
      }
      tables.append((entry.tag, bytes))
    }
    return assemble(flavor: flavor, tables: tables)
  }

  private static func tag(for flags: UInt8, reader: inout ByteReader) -> [UInt8]? {
    let index = Int(flags & 0x3F)
    if index == 0x3F { return reader.bytes(4) }
    guard index < knownTags.count else { return nil }
    return knownTags[index]
  }

  // MARK: - WOFF 2.0 glyf / loca / hmtx reconstruction

  private struct RebuiltGlyphs {
    var glyf: [UInt8] = []
    var loca: [UInt8] = []
    var xMins: [Int16] = []
  }

  private static func rebuildGlyf(_ data: [UInt8]) -> RebuiltGlyphs? {
    var reader = ByteReader(data)
    guard reader.skip(2),
      let options = reader.u16(),
      let glyphCount = reader.u16(),
      let indexFormat = reader.u16()
    else { return nil }
    let count = Int(glyphCount)
    let longLoca = indexFormat != 0
    var streamSizes: [Int] = []
    for _ in 0..<7 {
      guard let size = reader.int() else { return nil }
      streamSizes.append(size)
    }
    guard var contourReader = reader.subReader(count: streamSizes[0]),
      var pointReader = reader.subReader(count: streamSizes[1]),
      var flagReader = reader.subReader(count: streamSizes[2]),
      var glyphReader = reader.subReader(count: streamSizes[3]),
      var compositeReader = reader.subReader(count: streamSizes[4]),
      var bboxReader = reader.subReader(count: streamSizes[5]),
      var instructionReader = reader.subReader(count: streamSizes[6])
    else { return nil }

    let overlapBitmap: [UInt8]?
    if options & 1 != 0 {
      guard let bits = reader.bytes((count + 7) / 8) else { return nil }
      overlapBitmap = bits
    } else {
      overlapBitmap = nil
    }
    guard let bboxBitmap = bboxReader.bytes(((count + 31) / 32) * 4) else { return nil }

    var output = RebuiltGlyphs()
    output.xMins.reserveCapacity(count)
    var offsets: [Int] = []
    offsets.reserveCapacity(count + 1)

    for glyph in 0..<count {
      offsets.append(output.glyf.count)
      guard let contourCount = contourReader.i16() else { return nil }
      let givenBox: [UInt8]?
      if hasBit(bboxBitmap, glyph) {
        guard let box = bboxReader.bytes(8) else { return nil }
        givenBox = box
      } else {
        givenBox = nil
      }

      let xMin: Int16
      if contourCount == 0 {
        xMin = 0
      } else if contourCount < 0 {
        guard let box = givenBox else { return nil }
        let start = compositeReader.position
        var hasInstructions = false
        while true {
          guard let flags = compositeReader.u16(), compositeReader.skip(2) else { return nil }
          let argsLength = (flags & 0x0001) != 0 ? 4 : 2
          let scaleLength: Int
          if flags & 0x0008 != 0 {
            scaleLength = 2
          } else if flags & 0x0040 != 0 {
            scaleLength = 4
          } else if flags & 0x0080 != 0 {
            scaleLength = 8
          } else {
            scaleLength = 0
          }
          guard compositeReader.skip(argsLength + scaleLength) else { return nil }
          if flags & 0x0100 != 0 { hasInstructions = true }
          if flags & 0x0020 == 0 { break }
        }
        guard let components = compositeReader.slice(from: start, to: compositeReader.position) else {
          return nil
        }
        appendInt16(-1, to: &output.glyf)
        output.glyf.append(contentsOf: box)
        output.glyf.append(contentsOf: components)
        if hasInstructions {
          guard let length = glyphReader.u255(), length <= Int(UInt16.max),
            let instructions = instructionReader.bytes(length)
          else { return nil }
          appendUInt16(UInt16(length), to: &output.glyf)
          output.glyf.append(contentsOf: instructions)
        }
        xMin = Int16(bitPattern: (UInt16(box[0]) << 8) | UInt16(box[1]))
      } else {
        let overlap = overlapBitmap.map { hasBit($0, glyph) } ?? false
        guard
          let simpleXMin = rebuildSimpleGlyph(
            contourCount: contourCount,
            givenBox: givenBox,
            overlap: overlap,
            pointReader: &pointReader,
            flagReader: &flagReader,
            glyphReader: &glyphReader,
            instructionReader: &instructionReader,
            into: &output.glyf
          )
        else { return nil }
        xMin = simpleXMin
      }
      output.xMins.append(xMin)
      padToFourBytes(&output.glyf)
      guard output.glyf.count <= maximumFontBytes else { return nil }
    }
    offsets.append(output.glyf.count)

    output.loca.reserveCapacity(offsets.count * (longLoca ? 4 : 2))
    for offset in offsets {
      if longLoca {
        guard let value = UInt32(exactly: offset) else { return nil }
        appendUInt32(value, to: &output.loca)
      } else {
        guard let value = UInt16(exactly: offset / 2) else { return nil }
        appendUInt16(value, to: &output.loca)
      }
    }
    return output
  }

  private static func rebuildSimpleGlyph(
    contourCount: Int16,
    givenBox: [UInt8]?,
    overlap: Bool,
    pointReader: inout ByteReader,
    flagReader: inout ByteReader,
    glyphReader: inout ByteReader,
    instructionReader: inout ByteReader,
    into out: inout [UInt8]
  ) -> Int16? {
    let contours = Int(contourCount)
    var endPoints: [UInt16] = []
    endPoints.reserveCapacity(contours)
    var totalPoints = 0
    for _ in 0..<contours {
      guard let points = pointReader.u255() else { return nil }
      totalPoints += points
      guard totalPoints > 0, let end = UInt16(exactly: totalPoints - 1) else { return nil }
      endPoints.append(end)
    }

    guard let flags = flagReader.bytes(totalPoints) else { return nil }
    var coordinates: [(x: Int16, y: Int16, onCurve: Bool)] = []
    coordinates.reserveCapacity(totalPoints)
    var x: Int32 = 0
    var y: Int32 = 0
    for flag in flags {
      guard let delta = triplet(flag: flag & 0x7F, reader: &glyphReader) else { return nil }
      x += delta.dx
      y += delta.dy
      guard let px = Int16(exactly: x), let py = Int16(exactly: y) else { return nil }
      coordinates.append((px, py, (flag & 0x80) == 0))
    }

    guard let instructionLength = glyphReader.u255(), instructionLength <= Int(UInt16.max),
      let instructions = instructionReader.bytes(instructionLength)
    else { return nil }

    let bounds: [Int16]
    if let givenBox {
      bounds = stride(from: 0, to: 8, by: 2).map {
        Int16(bitPattern: (UInt16(givenBox[$0]) << 8) | UInt16(givenBox[$0 + 1]))
      }
    } else {
      let xs = coordinates.map(\.x)
      let ys = coordinates.map(\.y)
      bounds = [xs.min() ?? 0, ys.min() ?? 0, xs.max() ?? 0, ys.max() ?? 0]
    }

    appendInt16(contourCount, to: &out)
    for bound in bounds { appendInt16(bound, to: &out) }
    for end in endPoints { appendUInt16(end, to: &out) }
    appendUInt16(UInt16(instructionLength), to: &out)
    out.append(contentsOf: instructions)

    var xBytes: [UInt8] = []
    var yBytes: [UInt8] = []
    var lastX: Int16 = 0
    var lastY: Int16 = 0
    for (index, point) in coordinates.enumerated() {
      var flag: UInt8 = point.onCurve ? 0x01 : 0x00
      if index == 0 && overlap { flag |= 0x40 }
      flag |= packCoordinateDelta(Int32(point.x) - Int32(lastX), shortBit: 0x02, sameBit: 0x10, into: &xBytes)
      flag |= packCoordinateDelta(Int32(point.y) - Int32(lastY), shortBit: 0x04, sameBit: 0x20, into: &yBytes)
      out.append(flag)
      lastX = point.x
      lastY = point.y
    }
    out.append(contentsOf: xBytes)
    out.append(contentsOf: yBytes)
    return bounds.first ?? 0
  }

  private static func packCoordinateDelta(
    _ delta: Int32,
    shortBit: UInt8,
    sameBit: UInt8,
    into out: inout [UInt8]
  ) -> UInt8 {
    if delta == 0 { return sameBit }
    if delta.magnitude <= 255 {
      out.append(UInt8(delta.magnitude))
      return delta > 0 ? (shortBit | sameBit) : shortBit
    }
    let wide = Int16(clamping: delta)
    appendInt16(wide, to: &out)
    return 0
  }

  private static func triplet(flag: UInt8, reader: inout ByteReader) -> (dx: Int32, dy: Int32)? {
    func signed(_ bit: UInt8, _ value: Int32) -> Int32 {
      (bit & 1) != 0 ? value : -value
    }
    let f = Int32(flag)
    switch flag {
    case 0..<10:
      guard let b0 = reader.u8() else { return nil }
      return (0, signed(flag, ((f & 14) << 7) + Int32(b0)))
    case 10..<20:
      guard let b0 = reader.u8() else { return nil }
      return (signed(flag, (((f - 10) & 14) << 7) + Int32(b0)), 0)
    case 20..<84:
      guard let b1 = reader.u8() else { return nil }
      let b0 = f - 20
      let dx = 1 + (b0 & 0x30) + Int32(b1 >> 4)
      let dy = 1 + ((b0 & 0x0C) << 2) + Int32(b1 & 0x0F)
      return (signed(flag, dx), signed(flag >> 1, dy))
    case 84..<120:
      guard let b1 = reader.u8(), let b2 = reader.u8() else { return nil }
      let b0 = f - 84
      let dx = 1 + ((b0 / 12) << 8) + Int32(b1)
      let dy = 1 + (((b0 % 12) >> 2) << 8) + Int32(b2)
      return (signed(flag, dx), signed(flag >> 1, dy))
    case 120..<124:
      guard let b0 = reader.u8(), let b1 = reader.u8(), let b2 = reader.u8() else { return nil }
      let dx = (Int32(b0) << 4) + Int32(b1 >> 4)
      let dy = (Int32(b1 & 0x0F) << 8) + Int32(b2)
      return (signed(flag, dx), signed(flag >> 1, dy))
    default:
      guard let b0 = reader.u16(), let b1 = reader.u16() else { return nil }
      return (signed(flag, Int32(b0)), signed(flag >> 1, Int32(b1)))
    }
  }

  private static func rebuildHmtx(_ data: [UInt8], metricCount: Int, xMins: [Int16]) -> [UInt8]? {
    var reader = ByteReader(data)
    guard let flags = reader.u8(), (flags & 0xFC) == 0, (flags & 0x03) != 0 else { return nil }
    let glyphCount = xMins.count
    let metrics = min(metricCount, glyphCount)
    var advances: [UInt16] = []
    advances.reserveCapacity(metrics)
    for _ in 0..<metrics {
      guard let advance = reader.u16() else { return nil }
      advances.append(advance)
    }
    var bearings: [Int16] = []
    bearings.reserveCapacity(glyphCount)
    for (glyph, xMin) in xMins.enumerated() {
      let stored = glyph < metrics ? (flags & 1) == 0 : (flags & 2) == 0
      if stored {
        guard let bearing = reader.i16() else { return nil }
        bearings.append(bearing)
      } else {
        bearings.append(xMin)
      }
    }
    var out: [UInt8] = []
    out.reserveCapacity(metrics * 2 + glyphCount * 2)
    for (glyph, bearing) in bearings.enumerated() {
      if glyph < advances.count { appendUInt16(advances[glyph], to: &out) }
      appendInt16(bearing, to: &out)
    }
    return out
  }

  // MARK: - SFNT assembly

  private static func assemble(flavor: UInt32, tables: [(tag: [UInt8], bytes: [UInt8])]) -> Data {
    let sorted = tables.sorted { $0.tag.lexicographicallyPrecedes($1.tag) }
    let count = UInt16(clamping: sorted.count)
    let log = count > 0 ? UInt16(15 - count.leadingZeroBitCount) : 0
    let searchRange = (UInt16(1) << log) &* 16
    let entrySelector = log
    let rangeShift = count &* 16 &- searchRange

    var out: [UInt8] = []
    appendUInt32(flavor, to: &out)
    appendUInt16(count, to: &out)
    appendUInt16(searchRange, to: &out)
    appendUInt16(entrySelector, to: &out)
    appendUInt16(rangeShift, to: &out)

    var offset = 12 + 16 * sorted.count
    for table in sorted {
      out.append(contentsOf: table.tag)
      appendUInt32(checksum(table.bytes), to: &out)
      appendUInt32(UInt32(clamping: offset), to: &out)
      appendUInt32(UInt32(clamping: table.bytes.count), to: &out)
      offset += (table.bytes.count + 3) & ~3
    }
    for table in sorted {
      out.append(contentsOf: table.bytes)
      padToFourBytes(&out)
    }
    return Data(out)
  }

  private static func checksum(_ bytes: [UInt8]) -> UInt32 {
    var sum: UInt32 = 0
    var index = 0
    while index < bytes.count {
      var word: UInt32 = 0
      for shift in stride(from: 24, through: 0, by: -8) {
        let byte: UInt32 = index < bytes.count ? UInt32(bytes[index]) : 0
        word |= byte << UInt32(shift)
        index += 1
      }
      sum &+= word
    }
    return sum
  }

  // MARK: - Primitives

  private static func decode(_ input: [UInt8], expectedLength: Int, algorithm: compression_algorithm) -> [UInt8]? {
    guard expectedLength > 0, !input.isEmpty else { return expectedLength == 0 ? [] : nil }
    var output = [UInt8](repeating: 0, count: expectedLength)
    let decoded = input.withUnsafeBytes { source in
      output.withUnsafeMutableBytes { destination in
        compression_decode_buffer(
          destination.bindMemory(to: UInt8.self).baseAddress!,
          expectedLength,
          source.bindMemory(to: UInt8.self).baseAddress!,
          input.count,
          nil,
          algorithm
        )
      }
    }
    return decoded == expectedLength ? output : nil
  }

  private static func boundedSum(_ total: Int, _ next: Int) -> Int? {
    let (sum, overflow) = total.addingReportingOverflow(next)
    guard !overflow, next >= 0, sum <= maximumFontBytes else { return nil }
    return sum
  }

  private static func hasBit(_ bitmap: [UInt8], _ index: Int) -> Bool {
    let byteIndex = index / 8
    guard byteIndex < bitmap.count else { return false }
    return (bitmap[byteIndex] & (0x80 >> UInt8(index % 8))) != 0
  }

  private static func padToFourBytes(_ bytes: inout [UInt8]) {
    let remainder = bytes.count % 4
    if remainder != 0 { bytes.append(contentsOf: repeatElement(0, count: 4 - remainder)) }
  }

  private static func appendUInt16(_ value: UInt16, to bytes: inout [UInt8]) {
    bytes.append(UInt8(truncatingIfNeeded: value >> 8))
    bytes.append(UInt8(truncatingIfNeeded: value))
  }

  private static func appendInt16(_ value: Int16, to bytes: inout [UInt8]) {
    appendUInt16(UInt16(bitPattern: value), to: &bytes)
  }

  private static func appendUInt32(_ value: UInt32, to bytes: inout [UInt8]) {
    bytes.append(UInt8(truncatingIfNeeded: value >> 24))
    bytes.append(UInt8(truncatingIfNeeded: value >> 16))
    bytes.append(UInt8(truncatingIfNeeded: value >> 8))
    bytes.append(UInt8(truncatingIfNeeded: value))
  }

  /// Bounds-checked big-endian reader over font bytes.
  private struct ByteReader {
    let data: [UInt8]
    var position: Int = 0

    init(_ data: [UInt8]) {
      self.data = data
    }

    mutating func skip(_ count: Int) -> Bool {
      guard count >= 0, position + count <= data.count else { return false }
      position += count
      return true
    }

    mutating func bytes(_ count: Int) -> [UInt8]? {
      guard let slice = slice(at: position, count: count) else { return nil }
      position += count
      return slice
    }

    func slice(at offset: Int, count: Int) -> [UInt8]? {
      guard offset >= 0, count >= 0, offset <= data.count, count <= data.count - offset else { return nil }
      return Array(data[offset..<(offset + count)])
    }

    func slice(from start: Int, to end: Int) -> [UInt8]? {
      guard start >= 0, end >= start, end <= data.count else { return nil }
      return Array(data[start..<end])
    }

    mutating func subReader(count: Int) -> ByteReader? {
      bytes(count).map(ByteReader.init)
    }

    mutating func u8() -> UInt8? {
      guard position < data.count else { return nil }
      defer { position += 1 }
      return data[position]
    }

    mutating func u16() -> UInt16? {
      guard position + 2 <= data.count else { return nil }
      defer { position += 2 }
      return (UInt16(data[position]) << 8) | UInt16(data[position + 1])
    }

    mutating func i16() -> Int16? {
      u16().map(Int16.init(bitPattern:))
    }

    mutating func u32() -> UInt32? {
      guard position + 4 <= data.count else { return nil }
      defer { position += 4 }
      return (UInt32(data[position]) << 24) | (UInt32(data[position + 1]) << 16)
        | (UInt32(data[position + 2]) << 8) | UInt32(data[position + 3])
    }

    mutating func int() -> Int? {
      u32().flatMap { Int(exactly: $0) }
    }

    /// WOFF2 `UIntBase128`: one to five bytes, seven value bits each.
    mutating func base128() -> Int? {
      var value: UInt32 = 0
      for index in 0..<5 {
        guard let byte = u8() else { return nil }
        if (index == 0 && byte == 0x80) || (value & 0xFE00_0000) != 0 { return nil }
        value = (value << 7) | UInt32(byte & 0x7F)
        if (byte & 0x80) == 0 { return Int(exactly: value) }
      }
      return nil
    }

    /// WOFF2 `255UInt16`: one to three bytes.
    mutating func u255() -> Int? {
      guard let code = u8() else { return nil }
      switch code {
      case 253:
        return u16().map(Int.init)
      case 254:
        return u8().map { Int($0) + 506 }
      case 255:
        return u8().map { Int($0) + 253 }
      default:
        return Int(code)
      }
    }
  }
}
