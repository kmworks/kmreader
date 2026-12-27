import Foundation
import os

/// A visit stays registered until its last queued save finishes. Closing only
/// relinquishes interactive work. A manual status change also revokes old saves.
nonisolated final class ReaderProgressVisit: Sendable {
  private typealias Entry = (instance: String, book: String, revision: UInt64, open: Bool)
  private static let registry = OSAllocatedUnfairLock(
    initialState: (revision: UInt64(0), visits: [UUID: Entry]()))
  private let id = UUID()
  let instanceId: String
  let bookId: String

  init(instanceId: String, bookId: String) {
    self.instanceId = instanceId
    self.bookId = bookId
    Self.registry.withLock { state in
      state.visits[id] = (instanceId, bookId, state.revision, true)
    }
  }

  deinit {
    Self.registry.withLock { $0.visits[id] = nil }
  }

  static var currentRevision: UInt64 { registry.withLock { $0.revision } }

  var revision: UInt64 { Self.registry.withLock { $0.visits[id]?.revision ?? $0.revision } }

  func accepts(_ revision: UInt64) -> Bool {
    Self.registry.withLock { state in
      guard let visit = state.visits[id] else { return false }
      return visit.open && visit.revision == revision
    }
  }

  func close() {
    Self.registry.withLock { $0.visits[id]?.open = false }
  }

  static func hasOpenVisit(instanceId: String, bookId: String) -> Bool {
    registry.withLock { state in
      state.visits.values.contains { $0.open && $0.instance == instanceId && $0.book == bookId }
    }
  }

  static func retire(instanceId: String, bookIds: Set<String>) {
    registry.withLock { state in
      state.revision += 1
      for (id, visit) in state.visits where visit.instance == instanceId && bookIds.contains(visit.book) {
        state.visits[id]?.revision = state.revision
      }
    }
  }
}
