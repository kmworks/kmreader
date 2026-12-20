import Foundation

nonisolated struct RFDetrSegConfiguration: Codable, Sendable {
  let numSelect: Int

  init(numSelect: Int = 160) {
    self.numSelect = numSelect
  }

  init(from decoder: Decoder) throws {
    let container = try decoder.container(keyedBy: CodingKeys.self)
    numSelect = try container.decodeIfPresent(Int.self, forKey: .numSelect) ?? 160
  }

  enum CodingKeys: String, CodingKey {
    case numSelect = "num_select"
  }
}
