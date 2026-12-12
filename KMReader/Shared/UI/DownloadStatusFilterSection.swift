//
// DownloadStatusFilterSection.swift
//
//

import SwiftUI

struct DownloadStatusFilterSection: View {
  @Binding var selection: BrowseDownloadFilter
  let cases: [BrowseDownloadFilter]
  var isHidden: Bool = false

  @AppStorage("currentAccount") private var current: Current = .init()

  var body: some View {
    if !isHidden && !current.isLocal {
      Section(String(localized: "Download Status")) {
        Picker(String(localized: "Status"), selection: $selection) {
          ForEach(cases, id: \.self) { filter in
            Text(filter.displayName).tag(filter)
          }
        }
        .pickerStyle(.menu)
      }
    }
  }
}
