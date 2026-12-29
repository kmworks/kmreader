import Foundation

/// Identity and roles captured from one `Current` snapshot for evaluating offline
/// policies, so a server switch mid-transaction can never apply another account's
/// permissions. Pass `nil` to recount aggregates without evaluating policies.
nonisolated struct OfflinePolicyEvaluation: Sendable {
  let instanceId: String
  let capabilities: InstanceCapabilities

  init(current: Current) {
    self.instanceId = current.instanceId
    self.capabilities = InstanceCapabilities(
      current: current,
      connectionState: AppConfig.connectionState,
      profile: ServerProfileService.profile(instanceId: current.instanceId)
    )
  }

  static var current: OfflinePolicyEvaluation {
    OfflinePolicyEvaluation(current: AppConfig.current)
  }
}
