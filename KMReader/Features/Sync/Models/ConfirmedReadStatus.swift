import Foundation

nonisolated struct ConfirmedReadStatus: Sendable {
  let target: ReadStatusTarget
  let completed: Bool
  let legacyMembers: Set<String>
}
