import Foundation

struct EpubRemoteProgressOffer: Equatable {
  let deviceName: String?
  let modified: Date
  let chapterTitle: String
  let totalProgression: Double?
}
