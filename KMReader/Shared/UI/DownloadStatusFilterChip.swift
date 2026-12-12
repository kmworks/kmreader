//
// DownloadStatusFilterChip.swift
//
//

import SwiftUI

struct DownloadStatusFilterChip: View {
  let filter: BrowseDownloadFilter
  @Binding var openSheet: Bool
  var isHidden: Bool = false

  @AppStorage("currentAccount") private var current: Current = .init()

  var body: some View {
    if !isHidden && !current.isLocal && filter != .all {
      FilterChip(
        label: filter.displayName,
        systemImage: filter.icon,
        openSheet: $openSheet
      )
    }
  }
}
