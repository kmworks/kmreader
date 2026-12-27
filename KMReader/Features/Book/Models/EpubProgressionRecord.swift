import Foundation

/// A missing server locator is a known result. Absent or corrupt cache data has no record.
nonisolated enum EpubProgressionRecord: Codable, Sendable {
  case available(R2Progression)
  case missing

  private enum CodingKeys: CodingKey { case state, progression }
  private enum State: String, Codable { case available, missing }

  init(from decoder: Decoder) throws {
    let container = try decoder.container(keyedBy: CodingKeys.self)
    switch try container.decode(State.self, forKey: .state) {
    case .available: self = .available(try container.decode(R2Progression.self, forKey: .progression))
    case .missing: self = .missing
    }
  }

  func encode(to encoder: Encoder) throws {
    var container = encoder.container(keyedBy: CodingKeys.self)
    switch self {
    case .available(let value):
      try container.encode(State.available, forKey: .state)
      try container.encode(value, forKey: .progression)
    case .missing:
      try container.encode(State.missing, forKey: .state)
    }
  }

  init?(raw: Data?) {
    guard let raw else { return nil }
    if raw.isEmpty {
      self = .missing
      return
    }
    let decoder = R2ProgressionCodec.makeDecoder()
    if let record = try? decoder.decode(Self.self, from: raw) {
      self = record
      return
    }

    // Older downloads stored the server response directly, including empty locators.
    if let progression = try? decoder.decode(R2Progression.self, from: raw) {
      let locator = progression.locator
      let empty =
        locator.href.isEmpty && locator.type.isEmpty && locator.title == nil
        && locator.locations == nil && locator.text == nil && locator.koboSpan == nil
      self = empty ? .missing : .available(progression)
    } else if let object = try? JSONSerialization.jsonObject(with: raw) as? [String: Any],
      let locator = object["locator"] as? [String: Any], locator.isEmpty
    {
      self = .missing
    } else {
      return nil
    }
  }
}
