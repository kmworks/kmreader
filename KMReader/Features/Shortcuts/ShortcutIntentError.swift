//
// ShortcutIntentError.swift
//

#if os(iOS) || os(macOS)
  import AppIntents
  import Foundation

  /// Reasons a Shortcuts action refuses to run against the current server.
  enum ShortcutIntentError: Error, CustomLocalizedStringResourceConvertible {
    case notSignedIn
    case localLibrary
    case protectedServer
    case offline
    case notPermitted

    var localizedStringResource: LocalizedStringResource {
      switch self {
      case .notSignedIn:
        return "Sign in to a Komga server in KMReader first."
      case .localLibrary:
        return "Switch KMReader to a Komga server to download books."
      case .protectedServer:
        return "Shortcuts can't access protected servers."
      case .offline:
        return "KMReader is in offline mode."
      case .notPermitted:
        return "Your Komga account can't download books."
      }
    }
  }
#endif
