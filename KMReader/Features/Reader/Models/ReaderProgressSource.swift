import Foundation
import os

/// A reader and its queued saves share one source until a manual status change.
/// Only a new navigation can replace a retired source. The registry retains no readers.
nonisolated final class ReaderProgressSource: Sendable {
  private static let active = OSAllocatedUnfairLock(
    initialState: [UUID: (instance: String, book: String, series: String)]())
  private let id = UUID()
  let instanceId: String
  let bookId: String
  let seriesId: String

  init(instanceId: String, bookId: String, seriesId: String) {
    self.instanceId = instanceId
    self.bookId = bookId
    self.seriesId = seriesId
    Self.active.withLock { $0[id] = (instanceId, bookId, seriesId) }
  }

  deinit {
    Self.active.withLock { $0[id] = nil }
  }

  var isCurrent: Bool { Self.active.withLock { $0[id] != nil } }

  static func retire(instanceId: String, target: ReadStatusTarget, memberIds: Set<String>) {
    active.withLock { sources in
      sources = sources.filter { _, source in
        guard source.instance == instanceId else { return true }
        switch target {
        case .book(let id): return source.book != id
        case .series(let id): return source.series != id && !memberIds.contains(source.book)
        }
      }
    }
  }
}
