import Foundation

nonisolated struct HayaiOCRConfiguration: Codable, Sendable {
  let bosTokenID: Int32
  let eosTokenID: Int32
  let padTokenID: Int32
  let patchSize: Int
  let minPatches: Int
  let maxPatches: Int
  let maxScale: Double
  let textRopeOffset: Double
  let maxNewTokens: Int

  init(
    bosTokenID: Int32 = 16001,
    eosTokenID: Int32 = 16002,
    padTokenID: Int32 = 16000,
    patchSize: Int = 16,
    minPatches: Int = 64,
    maxPatches: Int = 512,
    maxScale: Double = 4.0,
    textRopeOffset: Double = 64.0,
    maxNewTokens: Int = 128
  ) {
    self.bosTokenID = bosTokenID
    self.eosTokenID = eosTokenID
    self.padTokenID = padTokenID
    self.patchSize = patchSize
    self.minPatches = minPatches
    self.maxPatches = maxPatches
    self.maxScale = maxScale
    self.textRopeOffset = textRopeOffset
    self.maxNewTokens = maxNewTokens
  }

  init(from decoder: Decoder) throws {
    let container = try decoder.container(keyedBy: CodingKeys.self)
    let defaults = Self()
    bosTokenID = try container.decodeIfPresent(Int32.self, forKey: .bosTokenID) ?? defaults.bosTokenID
    eosTokenID = try container.decodeIfPresent(Int32.self, forKey: .eosTokenID) ?? defaults.eosTokenID
    padTokenID = try container.decodeIfPresent(Int32.self, forKey: .padTokenID) ?? defaults.padTokenID
    patchSize = try container.decodeIfPresent(Int.self, forKey: .patchSize) ?? defaults.patchSize
    minPatches = try container.decodeIfPresent(Int.self, forKey: .minPatches) ?? defaults.minPatches
    maxPatches = try container.decodeIfPresent(Int.self, forKey: .maxPatches) ?? defaults.maxPatches
    maxScale = try container.decodeIfPresent(Double.self, forKey: .maxScale) ?? defaults.maxScale
    textRopeOffset = try container.decodeIfPresent(Double.self, forKey: .textRopeOffset) ?? defaults.textRopeOffset
    maxNewTokens = try container.decodeIfPresent(Int.self, forKey: .maxNewTokens) ?? defaults.maxNewTokens
  }

  static let visionDimension = 768

  var isValid: Bool {
    patchSize > 0 && patchSize * patchSize * 3 == Self.visionDimension
      && minPatches > 0 && maxPatches >= minPatches && maxScale > 0 && maxNewTokens > 0
  }

  func clamped(maxPatches patchLimit: Int?, maxNewTokens tokenLimit: Int?) -> Self {
    var resolvedMaxPatches = maxPatches
    if let patchLimit, patchLimit > 0 {
      resolvedMaxPatches = min(maxPatches, patchLimit)
    }
    var resolvedMaxNewTokens = maxNewTokens
    if let tokenLimit, tokenLimit > 0 {
      resolvedMaxNewTokens = min(maxNewTokens, tokenLimit)
    }
    return Self(
      bosTokenID: bosTokenID,
      eosTokenID: eosTokenID,
      padTokenID: padTokenID,
      patchSize: patchSize,
      minPatches: min(minPatches, resolvedMaxPatches),
      maxPatches: resolvedMaxPatches,
      maxScale: maxScale,
      textRopeOffset: textRopeOffset,
      maxNewTokens: resolvedMaxNewTokens
    )
  }

  enum CodingKeys: String, CodingKey {
    case bosTokenID = "bos_token_id"
    case eosTokenID = "eos_token_id"
    case padTokenID = "pad_token_id"
    case patchSize = "patch_size"
    case minPatches = "min_patches"
    case maxPatches = "max_patches"
    case maxScale = "max_scale"
    case textRopeOffset = "text_rope_offset"
    case maxNewTokens = "max_new_tokens"
  }
}
