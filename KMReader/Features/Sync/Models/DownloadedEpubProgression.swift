import Foundation

/// Only a cache entry observed as unknown can be filled by background discovery.
nonisolated struct DownloadedEpubProgression: Sendable {
  enum Cache: Sendable {
    case unknown(Data?)
    case missing
    case available(Date)
  }

  let bookId: String
  let progress: ReadProgress
  let cache: Cache
}
