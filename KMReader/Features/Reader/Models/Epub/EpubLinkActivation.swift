import Foundation

/// Unattributed links may display content but cannot resume recording.
struct EpubLinkActivation {
  let url: URL
  let input: ReaderNavigationAction?
}
