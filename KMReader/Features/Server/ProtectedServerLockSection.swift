//
// ProtectedServerLockSection.swift
//

#if os(iOS)
  import SwiftUI

  struct ProtectedServerLockSection: View {
    @AppStorage("lockProtectedServersInBackground") private var lockInBackground: Bool = false

    var body: some View {
      Section(footer: footer) {
        Toggle(String(localized: "Lock When Leaving the App"), isOn: $lockInBackground)
      }
    }

    private var footer: some View {
      Text(
        String(
          localized:
            "A protected server locks when the app goes to the background and asks you to authenticate when you return. After a restart, the app opens On My Device instead."
        )
      )
      .foregroundStyle(.secondary)
    }
  }
#endif
