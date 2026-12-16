//
// View+Handoff.swift
//
//

import Foundation
import SwiftUI

enum HandoffScope {
  case browse
  case reader(instanceId: String?)
}

extension View {
  func komgaHandoff(title: String, url: URL?, scope: HandoffScope) -> some View {
    modifier(HandoffActivityModifier(title: title, url: url, scope: scope))
  }
}

private struct HandoffActivityModifier: ViewModifier {
  let title: String
  let url: URL?
  let scope: HandoffScope

  @AppStorage("enableBrowseHandoff") private var enableBrowseHandoff: Bool = true
  @AppStorage("enableReaderHandoff") private var enableReaderHandoff: Bool = false
  @AppStorage("isLoggedInV2") private var isLoggedIn = false
  @AppStorage("currentAccount") private var current: Current = .init()

  private var isEnabled: Bool {
    switch scope {
    case .browse:
      return enableBrowseHandoff
    case .reader:
      return enableReaderHandoff
    }
  }

  /// Protected servers never hand their content to other devices.
  private var exposesContent: Bool {
    guard isLoggedIn, !current.protected, !current.instanceId.isEmpty else { return false }
    switch scope {
    case .browse: return true
    case .reader(let instanceId): return instanceId == current.instanceId
    }
  }

  func body(content: Content) -> some View {
    content.userActivity(
      NSUserActivityTypeBrowsingWeb, isActive: isEnabled && exposesContent && url != nil
    ) { activity in
      activity.title = title
      activity.webpageURL = url
      activity.isEligibleForHandoff = true
      activity.isEligibleForSearch = false
      activity.isEligibleForPublicIndexing = false
    }
  }
}
