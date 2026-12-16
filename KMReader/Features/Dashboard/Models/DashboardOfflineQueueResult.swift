//
// DashboardOfflineQueueResult.swift
//

/// Outcome of queueing a dashboard section's books for offline reading.
struct DashboardOfflineQueueResult: Sendable {
  let queuedCount: Int
  let foundBooks: Bool
}
