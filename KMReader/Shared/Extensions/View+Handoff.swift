//
// View+Handoff.swift
//
//

import Foundation
import SwiftUI

enum HandoffScope {
  case browse
  case reader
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
    !current.protected
  }

  func body(content: Content) -> some View {
    content.userActivity(NSUserActivityTypeBrowsingWeb) { activity in
      let isEligible = isEnabled && exposesContent && url != nil
      activity.title = exposesContent ? title : nil
      activity.webpageURL = exposesContent ? url : nil
      activity.isEligibleForHandoff = isEligible
      activity.isEligibleForSearch = false
      activity.isEligibleForPublicIndexing = false
    }
  }
}
