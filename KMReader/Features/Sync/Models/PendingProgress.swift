//
// PendingProgress.swift
//

import Foundation

nonisolated struct PendingProgress: Codable, Equatable, Sendable {
  var id: String
  var instanceId: String
  var bookId: String
  var seriesId: String?
  var page: Int
  var completed: Bool
  var createdAt: Date
  var progressionData: Data?

  init(
    instanceId: String,
    bookId: String,
    seriesId: String?,
    page: Int,
    completed: Bool,
    progressionData: Data? = nil,
    createdAt: Date = Date()
  ) {
    self.id = CompositeID.generate(instanceId: instanceId, id: bookId)
    self.instanceId = instanceId
    self.bookId = bookId
    self.seriesId = seriesId
    self.page = page
    self.completed = completed
    self.createdAt = createdAt
    self.progressionData = progressionData
  }
}
