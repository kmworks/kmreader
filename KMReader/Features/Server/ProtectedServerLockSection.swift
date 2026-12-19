//
// ProtectedServerLockSection.swift
//

#if os(iOS)
  import SwiftUI

  struct ProtectedServerLockSection: View {
    /// Non-protected servers that automatic leaving may switch to.
    let servers: [ServerDisplayItem]

    @AppStorage("lockProtectedServersInBackground") private var lockInBackground: Bool = false
    @AppStorage("leaveProtectedServerAutomatically") private var leavesAutomatically: Bool = false
    @AppStorage("protectedServerLeaveInstanceId") private var leaveInstanceId: String = ""

    var body: some View {
      Section(footer: footer) {
        Toggle(String(localized: "Lock When Leaving the App"), isOn: $lockInBackground)
        if lockInBackground {
          Toggle(String(localized: "Switch Automatically"), isOn: $leavesAutomatically)
        }
        if lockInBackground, leavesAutomatically {
          Picker(String(localized: "Switch To"), selection: $leaveInstanceId) {
            Text(String(localized: "On My Device")).tag("")
            ForEach(servers) { server in
              Text(server.displayName).tag(server.instanceId)
            }
          }
        }
      }
      .onChange(of: servers, initial: true) { _, servers in
        // The chosen server may have been deleted or made protected.
        if !servers.contains(where: { $0.instanceId == leaveInstanceId }) {
          leaveInstanceId = ""
        }
      }
    }

    @ViewBuilder
    private var footer: some View {
      if lockInBackground, leavesAutomatically {
        Text(
          String(
            localized:
              "Leaving the app always leaves a protected server. When you return, or after a restart, the app switches to the server chosen here without asking, or opens it offline if unreachable. Any other failure opens On My Device."
          )
        )
        .foregroundStyle(.secondary)
      } else {
        Text(
          String(
            localized:
              "A protected server locks when the app goes to the background and asks you to authenticate when you return. After a restart, the app opens On My Device instead."
          )
        )
        .foregroundStyle(.secondary)
      }
    }
  }
#endif
