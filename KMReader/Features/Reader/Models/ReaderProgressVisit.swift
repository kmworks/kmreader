import Foundation
import os

/// A turn can precede opening its destination book. Only a reset of that
/// destination can invalidate it, even when no visit existed at reset time.
nonisolated final class ReaderProgressVisit: Sendable {
  private struct Registry {
    var revision: UInt64 = 0
    var resets: [String: [String: UInt64]] = [:]
    var open: [UUID: (instance: String, book: String)] = [:]
  }

  private static let registry = OSAllocatedUnfairLock(initialState: Registry())
  private let id = UUID()
  let instanceId: String
  let bookId: String

  init(instanceId: String, bookId: String) {
    self.instanceId = instanceId
    self.bookId = bookId
    Self.registry.withLock { $0.open[id] = (instanceId, bookId) }
  }

  deinit { close() }

  static var currentRevision: UInt64 { registry.withLock { $0.revision } }

  var revision: UInt64 { Self.registry.withLock { $0.resets[instanceId]?[bookId] ?? 0 } }

  func accepts(_ revision: UInt64) -> Bool {
    Self.registry.withLock { state in
      state.open[id] != nil && (state.resets[instanceId]?[bookId] ?? 0) == revision
    }
  }

  func close() {
    Self.registry.withLock { $0.open[id] = nil }
  }

  static func hasOpenVisit(instanceId: String, bookId: String) -> Bool {
    registry.withLock { state in
      state.open.values.contains { $0.instance == instanceId && $0.book == bookId }
    }
  }

  static func retire(instanceId: String, bookIds: Set<String>) {
    guard !bookIds.isEmpty else { return }
    registry.withLock { state in
      state.revision += 1
      for bookId in bookIds {
        state.resets[instanceId, default: [:]][bookId] = state.revision
      }
    }
  }
}
