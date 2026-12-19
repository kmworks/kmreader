#!/usr/bin/env swift  // Generates manga-like CBZ fixtures for eyeballing reader page transitions.  // Every page has a distinct hue band, a huge page number, panels, speech bubbles,  // screentone, and a direction arrow, so the old and new page are easy to tell apart.  //
// Usage: swift misc/make_test_comics.swift <output-dir>

import AppKit
import Foundation

struct BookSpec {
  let series: String
  let title: String
  let pageCount: Int
  let rightToLeft: Bool
  let widePages: Set<Int>
}

let pageSize = CGSize(width: 1200, height: 1800)

let books = [
  BookSpec(series: "Transition Test", title: "Vol 1", pageCount: 16, rightToLeft: false, widePages: []),
  BookSpec(series: "Transition Test", title: "Vol 2", pageCount: 16, rightToLeft: false, widePages: [6, 11]),
  BookSpec(series: "Transition Test RTL", title: "Vol 1", pageCount: 16, rightToLeft: true, widePages: [7]),
]

func font(_ size: CGFloat, bold: Bool = true) -> NSFont {
  NSFont(name: bold ? "Avenir Next Heavy" : "Avenir Next Medium", size: size)
    ?? NSFont.boldSystemFont(ofSize: size)
}

func drawText(_ text: String, in rect: CGRect, size: CGFloat, color: NSColor, bold: Bool = true) {
  let style = NSMutableParagraphStyle()
  style.alignment = .center
  let attributes: [NSAttributedString.Key: Any] = [
    .font: font(size, bold: bold), .foregroundColor: color, .paragraphStyle: style,
  ]
  let string = NSAttributedString(string: text, attributes: attributes)
  let height = string.boundingRect(with: rect.size, options: [.usesLineFragmentOrigin]).height
  string.draw(
    with: CGRect(x: rect.minX, y: rect.midY - height / 2, width: rect.width, height: height),
    options: [.usesLineFragmentOrigin]
  )
}

func screentone(_ context: CGContext, rect: CGRect, spacing: CGFloat, radius: CGFloat) {
  context.saveGState()
  context.clip(to: rect)
  context.setFillColor(NSColor(white: 0, alpha: 0.55).cgColor)
  var row = 0
  var y = rect.minY
  while y < rect.maxY {
    var x = rect.minX + (row.isMultiple(of: 2) ? 0 : spacing / 2)
    while x < rect.maxX {
      context.fillEllipse(in: CGRect(x: x - radius, y: y - radius, width: radius * 2, height: radius * 2))
      x += spacing
    }
    y += spacing * 0.866
    row += 1
  }
  context.restoreGState()
}

func speedLines(_ context: CGContext, rect: CGRect, seed: Int) {
  context.saveGState()
  context.clip(to: rect)
  context.setStrokeColor(NSColor.black.cgColor)
  let center = CGPoint(x: rect.midX, y: rect.midY)
  var generator = SeededGenerator(seed: UInt64(seed))
  for index in 0..<90 {
    let angle = CGFloat(index) / 90 * .pi * 2 + CGFloat.random(in: -0.02...0.02, using: &generator)
    let inner = CGFloat.random(in: 0.25...0.45, using: &generator) * min(rect.width, rect.height)
    context.setLineWidth(CGFloat.random(in: 1...5, using: &generator))
    context.move(to: CGPoint(x: center.x + cos(angle) * inner, y: center.y + sin(angle) * inner))
    context.addLine(to: CGPoint(x: center.x + cos(angle) * 2000, y: center.y + sin(angle) * 2000))
    context.strokePath()
  }
  context.restoreGState()
}

func bubble(_ context: CGContext, center: CGPoint, size: CGSize, lines: Int, seed: Int) {
  let rect = CGRect(x: center.x - size.width / 2, y: center.y - size.height / 2, width: size.width, height: size.height)
  context.setFillColor(NSColor.white.cgColor)
  context.setStrokeColor(NSColor.black.cgColor)
  context.setLineWidth(5)
  context.fillEllipse(in: rect)
  context.strokeEllipse(in: rect)
  var generator = SeededGenerator(seed: UInt64(seed))
  context.setFillColor(NSColor(white: 0.15, alpha: 1).cgColor)
  let lineHeight: CGFloat = 22
  let top = rect.midY + CGFloat(lines - 1) * lineHeight / 2
  for line in 0..<lines {
    let width = rect.width * CGFloat.random(in: 0.35...0.6, using: &generator)
    context.fill(CGRect(x: rect.midX - width / 2, y: top - CGFloat(line) * lineHeight - 6, width: width, height: 12))
  }
}

struct SeededGenerator: RandomNumberGenerator {
  var state: UInt64
  init(seed: UInt64) { state = seed &* 0x9E37_79B9_7F4A_7C15 | 1 }
  mutating func next() -> UInt64 {
    state ^= state << 13
    state ^= state >> 7
    state ^= state << 17
    return state
  }
}

func renderPage(book: BookSpec, page: Int, wide: Bool) -> Data? {
  let size = wide ? CGSize(width: pageSize.width * 2, height: pageSize.height) : pageSize
  guard
    let rep = NSBitmapImageRep(
      bitmapDataPlanes: nil, pixelsWide: Int(size.width), pixelsHigh: Int(size.height),
      bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
      colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0
    ), let graphics = NSGraphicsContext(bitmapImageRep: rep)
  else { return nil }
  NSGraphicsContext.saveGraphicsState()
  NSGraphicsContext.current = graphics
  let context = graphics.cgContext
  var generator = SeededGenerator(seed: UInt64(page * 7919 + book.title.count * 31 + (book.rightToLeft ? 1 : 0)))

  let hue = CGFloat(page - 1) / CGFloat(book.pageCount)
  let accent = NSColor(hue: hue, saturation: 0.75, brightness: 0.9, alpha: 1)
  context.setFillColor(NSColor(white: 0.97, alpha: 1).cgColor)
  context.fill(CGRect(origin: .zero, size: size))

  // Header band carrying the page identity.
  let margin: CGFloat = 60
  let header = CGRect(x: margin, y: size.height - margin - 220, width: size.width - margin * 2, height: 220)
  context.setFillColor(accent.cgColor)
  context.fill(header)
  context.setStrokeColor(NSColor.black.cgColor)
  context.setLineWidth(8)
  context.stroke(header)
  let label = wide ? "\(page) – SPREAD" : "\(page)"
  drawText(label, in: header.insetBy(dx: 20, dy: 0), size: 170, color: .black)
  drawText(
    "\(book.series) · \(book.title)\(book.rightToLeft ? " · RTL" : "")",
    in: CGRect(x: margin, y: margin / 2 - 15, width: size.width - margin * 2, height: 40),
    size: 28, color: NSColor(white: 0.3, alpha: 1), bold: false
  )

  // Panel grid: alternate layouts so consecutive pages differ in structure too.
  let body = CGRect(x: margin, y: margin + 40, width: size.width - margin * 2, height: header.minY - margin - 70)
  let gutter: CGFloat = 24
  var panels: [CGRect] = []
  let rows = [2, 3, 3, 4][page % 4]
  let rowHeight = (body.height - gutter * CGFloat(rows - 1)) / CGFloat(rows)
  for row in 0..<rows {
    let y = body.maxY - CGFloat(row + 1) * rowHeight - CGFloat(row) * gutter
    let columns = (row + page) % 3 == 0 ? 1 : 2
    let split = CGFloat.random(in: 0.35...0.65, using: &generator)
    if columns == 1 {
      panels.append(CGRect(x: body.minX, y: y, width: body.width, height: rowHeight))
    } else {
      let leftWidth = (body.width - gutter) * split
      panels.append(CGRect(x: body.minX, y: y, width: leftWidth, height: rowHeight))
      panels.append(
        CGRect(x: body.minX + leftWidth + gutter, y: y, width: body.width - leftWidth - gutter, height: rowHeight))
    }
  }

  for (index, panel) in panels.enumerated() {
    switch (index + page) % 4 {
    case 0:
      speedLines(context, rect: panel, seed: page * 100 + index)
    case 1:
      screentone(context, rect: panel, spacing: 14, radius: 3.2)
    case 2:
      context.setFillColor(accent.withAlphaComponent(0.35).cgColor)
      context.fill(panel)
    default:
      context.setFillColor(NSColor(white: 0.12, alpha: 1).cgColor)
      context.fill(panel.insetBy(dx: panel.width * 0.3, dy: panel.height * 0.2))
    }
    if panel.width > 300, panel.height > 250 {
      let bubbleSize = CGSize(width: min(panel.width * 0.55, 380), height: min(panel.height * 0.45, 200))
      let center = CGPoint(
        x: panel.minX + bubbleSize.width / 2
          + CGFloat.random(in: 20...max(panel.width - bubbleSize.width - 20, 21), using: &generator),
        y: panel.minY + bubbleSize.height / 2
          + CGFloat.random(in: 20...max(panel.height - bubbleSize.height - 20, 21), using: &generator)
      )
      bubble(
        context, center: center, size: bubbleSize, lines: Int.random(in: 2...4, using: &generator),
        seed: page * 13 + index)
    }
    context.setStrokeColor(NSColor.black.cgColor)
    context.setLineWidth(6)
    context.stroke(panel)
  }

  // Reading-direction arrow on the page's outgoing edge.
  let arrow = book.rightToLeft ? "◀" : "▶"
  drawText(
    arrow, in: CGRect(x: size.width / 2 - 100, y: body.midY - 100, width: 200, height: 200), size: 150,
    color: accent.shadow(withLevel: 0.4) ?? .black)

  NSGraphicsContext.restoreGraphicsState()
  return rep.representation(using: .jpeg, properties: [.compressionFactor: 0.85])
}

func comicInfo(for book: BookSpec, number: Int) -> String {
  """
  <?xml version="1.0" encoding="utf-8"?>
  <ComicInfo xmlns:xsi="http://www.w3.org/2001/XMLSchema-instance" xmlns:xsd="http://www.w3.org/2001/XMLSchema">
    <Title>\(book.title)</Title>
    <Series>\(book.series)</Series>
    <Number>\(number)</Number>
    <PageCount>\(book.pageCount)</PageCount>
    <Manga>\(book.rightToLeft ? "YesAndRightToLeft" : "No")</Manga>
  </ComicInfo>
  """
}

guard CommandLine.arguments.count == 2 else {
  print("usage: swift misc/make_test_comics.swift <output-dir>")
  exit(1)
}
let outputDir = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
let fileManager = FileManager.default

for book in books {
  let number = Int(book.title.filter(\.isNumber)) ?? 1
  let seriesDir = outputDir.appendingPathComponent(book.series, isDirectory: true)
  let staging = fileManager.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
  try fileManager.createDirectory(at: staging, withIntermediateDirectories: true)
  try fileManager.createDirectory(at: seriesDir, withIntermediateDirectories: true)

  for page in 1...book.pageCount {
    guard let data = renderPage(book: book, page: page, wide: book.widePages.contains(page)) else {
      print("failed to render page \(page)")
      exit(1)
    }
    try data.write(to: staging.appendingPathComponent(String(format: "%03d.jpg", page)))
  }
  try comicInfo(for: book, number: number).write(
    to: staging.appendingPathComponent("ComicInfo.xml"), atomically: true, encoding: .utf8)

  let archive = seriesDir.appendingPathComponent("\(book.series) \(book.title).cbz")
  try? fileManager.removeItem(at: archive)
  let zip = Process()
  zip.executableURL = URL(fileURLWithPath: "/usr/bin/zip")
  zip.currentDirectoryURL = staging
  zip.arguments = ["-q", "-0", "-r", archive.path, "."]
  try zip.run()
  zip.waitUntilExit()
  try? fileManager.removeItem(at: staging)
  print("wrote \(archive.path)")
}
