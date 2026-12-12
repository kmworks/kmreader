import Foundation

nonisolated enum FontFamilyChoice: Hashable, Identifiable, Sendable {
  case publisher
  case system(String)

  static let publisherStorageValue = "__kmreader_publisher_default__"
  static let publisherDisplayValue = String(localized: "Publisher Default")

  var id: String { rawValue }

  var rawValue: String {
    switch self {
    case .publisher: return FontFamilyChoice.publisherStorageValue
    case .system(let name): return name
    }
  }

  init(rawValue: String) {
    if rawValue == FontFamilyChoice.publisherStorageValue {
      self = .publisher
    } else {
      self = .system(rawValue)
    }
  }

  var displayName: String {
    switch self {
    case .publisher: return FontFamilyChoice.publisherDisplayValue
    case .system(let name): return name
    }
  }

  var fontName: String? {
    switch self {
    case .publisher: return nil
    case .system(let name): return name
    }
  }
}
