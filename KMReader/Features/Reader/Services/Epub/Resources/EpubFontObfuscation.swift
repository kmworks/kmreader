import CryptoKit
import Foundation

/// Reveals EPUB embedded fonts obfuscated with the IDPF (`encryption.xml`
/// `http://www.idpf.org/2008/embedding`) or legacy Adobe
/// (`http://ns.adobe.com/pdf/enc#RC`) schemes.
nonisolated enum EpubFontObfuscation {
  enum Algorithm: String, CaseIterable, Sendable {
    case idpf = "http://www.idpf.org/2008/embedding"
    case adobe = "http://ns.adobe.com/pdf/enc#RC"

    init?(uri: String) {
      let normalized = uri.lowercased()
      guard let match = Algorithm.allCases.first(where: { $0.rawValue.lowercased() == normalized }) else { return nil }
      self = match
    }

    var obfuscatedSpan: Int {
      switch self {
      case .idpf: return EpubFontObfuscation.idpfSpan
      case .adobe: return EpubFontObfuscation.adobeSpan
      }
    }
  }

  struct KeySet: Sendable {
    let idpf: [[UInt8]]
    let adobe: [[UInt8]]

    var isEmpty: Bool { idpf.isEmpty && adobe.isEmpty }
  }

  private static let idpfSpan = 1040
  private static let adobeSpan = 1024
  private static let fontSignatures: [[UInt8]] = [
    [0x00, 0x01, 0x00, 0x00],
    Array("OTTO".utf8),
    Array("true".utf8),
    Array("ttcf".utf8),
    Array("wOFF".utf8),
    Array("wOF2".utf8),
  ]

  /// Normalized archive paths of font-obfuscated resources in `encryption.xml`.
  static func obfuscatedPaths(
    in encryptionXML: Data,
    normalizePath: (String) -> String?
  ) -> [String: Algorithm] {
    let delegate = EncryptionXMLDelegate()
    let parser = XMLParser(data: LocalEpubXMLSupport.sanitizeXMLData(encryptionXML))
    parser.delegate = delegate
    // Keep whatever was collected before a malformed trailing section.
    _ = parser.parse()
    var result: [String: Algorithm] = [:]
    for entry in delegate.entries {
      guard let algorithm = entry.algorithm, let uri = entry.uri else { continue }
      let decoded = uri.removingPercentEncoding ?? uri
      guard let path = normalizePath(decoded) else { continue }
      result[path] = algorithm
    }
    return result
  }

  /// `dc:identifier` values from the OPF named by `container.xml`, unique identifier first.
  static func publicationIdentifiers(containerXML: Data, readPackage: (String) -> Data?) -> [String] {
    let containerDelegate = ContainerXMLDelegate()
    let containerParser = XMLParser(data: LocalEpubXMLSupport.sanitizeXMLData(containerXML))
    containerParser.delegate = containerDelegate
    _ = containerParser.parse()
    guard let packagePath = containerDelegate.rootfilePaths.first,
      let packageData = readPackage(packagePath)
    else { return [] }

    let packageDelegate = PackageIdentifierDelegate()
    let packageParser = XMLParser(data: LocalEpubXMLSupport.sanitizeXMLData(packageData))
    packageParser.delegate = packageDelegate
    _ = packageParser.parse()
    return packageDelegate.orderedIdentifiers
  }

  static func makeKeys(identifiers: [String]) -> KeySet {
    var idpf: [[UInt8]] = []
    var adobe: [[UInt8]] = []
    var seen: Set<String> = []
    for identifier in identifiers {
      let bare = String(identifier.filter { $0 != " " && $0 != "\t" && $0 != "\r" && $0 != "\n" })
      guard !bare.isEmpty, seen.insert(bare).inserted else { continue }
      idpf.append(Array(Insecure.SHA1.hash(data: Data(bare.utf8))))
      if let uuid = uuidBytes(from: bare) {
        adobe.append(uuid)
      }
    }
    return KeySet(idpf: idpf, adobe: adobe)
  }

  /// Returns the revealed leading bytes (at most `algorithm.obfuscatedSpan`) for
  /// the first key whose unmasked header is a font signature, or `nil` when no
  /// key fits. Only these leading bytes differ from the obfuscated file.
  static func revealHeader(_ header: Data, algorithm: Algorithm, keys: KeySet) -> Data? {
    guard header.count >= 4 else { return nil }
    let candidates = algorithm == .idpf ? keys.idpf : keys.adobe
    var bytes = [UInt8](header)
    for key in candidates where !key.isEmpty {
      var signature = Array(bytes[0..<4])
      for index in 0..<4 {
        signature[index] ^= key[index % key.count]
      }
      guard fontSignatures.contains(signature) else { continue }
      for index in 0..<bytes.count {
        bytes[index] ^= key[index % key.count]
      }
      return Data(bytes)
    }
    return nil
  }

  private static func uuidBytes(from identifier: String) -> [UInt8]? {
    let lower = identifier.lowercased()
    let body = lower.hasPrefix("urn:uuid:") ? String(lower.dropFirst("urn:uuid:".count)) : lower
    let digits = Array(body.filter { $0 != "-" }.utf8)
    guard digits.count == 32 else { return nil }
    var bytes: [UInt8] = []
    bytes.reserveCapacity(16)
    for index in stride(from: 0, to: 32, by: 2) {
      guard let high = hexNibble(digits[index]), let low = hexNibble(digits[index + 1]) else { return nil }
      bytes.append((high << 4) | low)
    }
    return bytes
  }

  private static func hexNibble(_ byte: UInt8) -> UInt8? {
    switch byte {
    case 0x30...0x39: return byte - 0x30
    case 0x61...0x66: return byte - 0x61 + 10
    default: return nil
    }
  }

  private static func localName(_ name: String) -> String {
    let part = name.split(separator: ":").last.map(String.init) ?? name
    return part.lowercased()
  }

  private final class EncryptionXMLDelegate: NSObject, XMLParserDelegate {
    struct Entry {
      var algorithm: Algorithm?
      var uri: String?
    }

    var entries: [Entry] = []
    private var current: Entry?

    func parser(
      _ parser: XMLParser,
      didStartElement elementName: String,
      namespaceURI: String?,
      qualifiedName qName: String?,
      attributes attributeDict: [String: String] = [:]
    ) {
      let attributes = Dictionary(
        attributeDict.map { (EpubFontObfuscation.localName($0.key), $0.value) },
        uniquingKeysWith: { first, _ in first }
      )
      switch EpubFontObfuscation.localName(elementName) {
      case "encrypteddata":
        current = Entry()
      case "encryptionmethod":
        if let raw = attributes["algorithm"]?.trimmingCharacters(in: .whitespacesAndNewlines) {
          current?.algorithm = Algorithm(uri: raw)
        }
      case "cipherreference":
        current?.uri = attributes["uri"]
      default:
        break
      }
    }

    func parser(
      _ parser: XMLParser,
      didEndElement elementName: String,
      namespaceURI: String?,
      qualifiedName qName: String?
    ) {
      guard EpubFontObfuscation.localName(elementName) == "encrypteddata", let entry = current else { return }
      entries.append(entry)
      current = nil
    }
  }

  private final class ContainerXMLDelegate: NSObject, XMLParserDelegate {
    var rootfilePaths: [String] = []

    func parser(
      _ parser: XMLParser,
      didStartElement elementName: String,
      namespaceURI: String?,
      qualifiedName qName: String?,
      attributes attributeDict: [String: String] = [:]
    ) {
      guard EpubFontObfuscation.localName(elementName) == "rootfile" else { return }
      for (key, value) in attributeDict where EpubFontObfuscation.localName(key) == "full-path" {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty { rootfilePaths.append(trimmed) }
      }
    }
  }

  private final class PackageIdentifierDelegate: NSObject, XMLParserDelegate {
    private var uniqueIdentifierID: String?
    private var identifiers: [(id: String?, value: String)] = []
    private var currentID: String?
    private var currentText: String?

    var orderedIdentifiers: [String] {
      let primary = identifiers.filter { $0.id != nil && $0.id == uniqueIdentifierID }.map(\.value)
      let rest = identifiers.filter { $0.id == nil || $0.id != uniqueIdentifierID }.map(\.value)
      return primary + rest
    }

    func parser(
      _ parser: XMLParser,
      didStartElement elementName: String,
      namespaceURI: String?,
      qualifiedName qName: String?,
      attributes attributeDict: [String: String] = [:]
    ) {
      switch EpubFontObfuscation.localName(elementName) {
      case "package":
        for (key, value) in attributeDict where EpubFontObfuscation.localName(key) == "unique-identifier" {
          uniqueIdentifierID = value
        }
      case "identifier":
        currentID = attributeDict.first { EpubFontObfuscation.localName($0.key) == "id" }?.value
        currentText = ""
      default:
        break
      }
    }

    func parser(_ parser: XMLParser, foundCharacters string: String) {
      if currentText != nil { currentText? += string }
    }

    func parser(
      _ parser: XMLParser,
      didEndElement elementName: String,
      namespaceURI: String?,
      qualifiedName qName: String?
    ) {
      guard EpubFontObfuscation.localName(elementName) == "identifier", let text = currentText else { return }
      let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
      if !trimmed.isEmpty { identifiers.append((currentID, trimmed)) }
      currentID = nil
      currentText = nil
    }
  }
}
