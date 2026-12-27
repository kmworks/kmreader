import Foundation
import os

/// A reader and its queued saves share one source until a manual status change.
/// Only a new navigation can replace a retired source. The registry retains no readers.
nonisolated final class ReaderProgressSource: Sendable {
  private static let active = OSAllocatedUnfairLock(
    initialState: [UUID: (instance: String, book: String)]())
  private let id = UUID()
  let instanceId: String
  let bookId: String

  init(instanceId: String, bookId: String) {
    self.instanceId = instanceId
    self.bookId = bookId
    Self.active.withLock { $0[id] = (instanceId, bookId) }
  }

  deinit {
    Self.active.withLock { $0[id] = nil }
  }

  var isCurrent: Bool { Self.active.withLock { $0[id] != nil } }

  static func retire(instanceId: String, bookIds: Set<String>) {
    active.withLock { sources in
      sources = sources.filter { _, source in
        source.instance != instanceId || !bookIds.contains(source.book)
      }
    }
  }
}
