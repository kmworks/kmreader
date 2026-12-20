import Foundation

nonisolated struct ModelPackageLabel: Codable, Hashable, Sendable {
  let name: String
  let recognize: Bool
  let orientation: String?
  let threshold: Double?

  init(name: String, recognize: Bool, orientation: String? = nil, threshold: Double? = nil) {
    self.name = name
    self.recognize = recognize
    self.orientation = orientation
    self.threshold = threshold
  }

  var isValid: Bool {
    guard !name.isEmpty else { return false }
    if let threshold, !(threshold.isFinite && (0...1).contains(threshold)) { return false }
    guard let orientation else { return true }
    return ["unknown", "horizontal", "vertical"].contains(orientation)
  }
}
