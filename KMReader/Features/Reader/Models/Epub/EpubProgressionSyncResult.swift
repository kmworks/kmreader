import Foundation

enum EpubProgressionSyncResult {
  case available(R2Progression)
  case missing
  case retryableFailure
  case unavailable
}
