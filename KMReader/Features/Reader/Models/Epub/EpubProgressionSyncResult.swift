import Foundation

enum EpubProgressionSyncResult {
  case available(R2Progression)
  case superseded
  case missing
  case failed
}
