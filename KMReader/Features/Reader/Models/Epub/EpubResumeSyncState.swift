import Foundation

enum EpubResumeSyncState {
  case ready
  case checking
  case offered(R2Progression)

  var allowsUpload: Bool {
    if case .ready = self { return true }
    return false
  }

  var offeredProgression: R2Progression? {
    if case .offered(let progression) = self { return progression }
    return nil
  }
}
