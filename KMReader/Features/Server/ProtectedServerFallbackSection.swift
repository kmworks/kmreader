//
// ProtectedServerFallbackSection.swift
//

#if os(iOS)
  import SwiftUI

  struct ProtectedServerFallbackSection: View {
    let servers: [ServerDisplayItem]

    @AppStorage("protectedServerLeaveBehavior")
    private var behavior: ProtectedServerLeaveBehavior = .off
    @AppStorage("protectedServerFallbackInstanceId") private var fallbackInstanceId: String = ""

    var body: some View {
      Section(footer: footer) {
        Picker(String(localized: "When Leaving a Protected Server"), selection: $behavior) {
          ForEach(ProtectedServerLeaveBehavior.allCases, id: \.self) { behavior in
            Text(behavior.displayName).tag(behavior)
          }
        }
        if behavior != .off {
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
            "Lock asks you to authenticate when you return. Switch Automatically changes to the server chosen here. After a restart, both switch to it."
        )
      )
      .foregroundStyle(.secondary)
    }
  }
#endif
