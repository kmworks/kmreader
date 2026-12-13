//
// ProtectedServerFallbackSection.swift
//

#if os(iOS)
  import SwiftUI

  struct ProtectedServerFallbackSection: View {
    let servers: [ServerDisplayItem]

    @AppStorage("protectedServerAutoSwitch") private var autoSwitch: Bool = false
    @AppStorage("protectedServerFallbackInstanceId") private var fallbackInstanceId: String = ""

    var body: some View {
      Section(footer: footer) {
        Toggle(String(localized: "Leave Protected Server in Background"), isOn: $autoSwitch)
        if autoSwitch {
          Picker(String(localized: "Switch To"), selection: $fallbackInstanceId) {
            Text(String(localized: "On My Device")).tag("")
            ForEach(servers) { server in
              Text(server.displayName).tag(server.instanceId)
            }
          }
        }
      }
      .onChange(of: servers, initial: true) { _, servers in
        // The chosen server may have been deleted or marked protected.
        if !servers.contains(where: { $0.instanceId == fallbackInstanceId }) {
          fallbackInstanceId = ""
        }
      }
    }

    private var footer: some View {
      Text(
        String(
          localized:
            "When the app goes to the background, protected servers lock. If one is active, the app switches to the server chosen here."
        )
      )
      .foregroundStyle(.secondary)
    }
  }
#endif
