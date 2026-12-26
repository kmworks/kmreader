//
// ReaderPreferencesView.swift
//
//

import SwiftUI

/// Settings shared by all readers (DIVINA, EPUB, PDF). Per-reader options
/// stay in the per-reader pages and the in-reader sheets.
struct ReaderPreferencesView: View {
  @AppStorage("offlineFirstReading") private var offlineFirstReading: Bool = false
  @AppStorage("offlineAutoDeleteRead") private var autoDeleteRead: Bool = false
  @AppStorage("progressRecordingThreshold") private var progressRecordingThreshold: Int =
    AppConfig.progressRecordingThreshold
  @AppStorage("spaceKeyAction") private var spaceKeyAction: SpaceKeyAction = .toggleControls
  @AppStorage("showKeyboardHelpOverlay") private var showKeyboardHelpOverlay: Bool = true
  #if os(iOS)
    @AppStorage("enableReaderLiveActivity") private var enableReaderLiveActivity: Bool = true
    @AppStorage("volumeButtonPageTurnEnabled") private var volumeButtonPageTurnEnabled: Bool = false
    @AppStorage("pencilSqueezeEnabled")
    private var pencilSqueezeEnabled: Bool = AppConfig.pencilSqueezeEnabled
    @AppStorage("pencilSqueezeSingleAction")
    private var pencilSqueezeSingleAction: ReaderPencilAction = AppConfig.pencilSqueezeSingleAction
    @AppStorage("pencilSqueezeDoubleAction")
    private var pencilSqueezeDoubleAction: ReaderPencilAction = AppConfig.pencilSqueezeDoubleAction
    @AppStorage("pencilSqueezeLongAction")
    private var pencilSqueezeLongAction: ReaderPencilAction = AppConfig.pencilSqueezeLongAction
    @AppStorage("pencilDoubleTapEnabled")
    private var pencilDoubleTapEnabled: Bool = AppConfig.pencilDoubleTapEnabled
    @AppStorage("pencilDoubleTapAction")
    private var pencilDoubleTapAction: ReaderPencilAction = AppConfig.pencilDoubleTapAction
  #endif
  #if os(iOS) || os(tvOS)
    @AppStorage("keepScreenAwakeWhileReading") private var keepScreenAwakeWhileReading: Bool = false
  #endif
  #if os(macOS)
    @AppStorage("autoFullscreenOnOpen") private var autoFullscreenOnOpen: Bool = false
  #endif

  @State private var showingAutoDeleteAlert = false

  private var autoDeleteReadBinding: Binding<Bool> {
    Binding(
      get: { autoDeleteRead },
      set: { newValue in
        if newValue {
          showingAutoDeleteAlert = true
        } else {
          withAnimation {
            autoDeleteRead = false
          }
        }
      }
    )
  }

  var body: some View {
    Form {
      Section(header: Text(String(localized: "Offline Reading"))) {
        Toggle(isOn: $offlineFirstReading) {
          VStack(alignment: .leading, spacing: 4) {
            Text(String(localized: "Offline-first Reading"))
            Text(
              String(localized: "Download books before opening them, then read from local storage.")
            )
            .font(.caption)
            .foregroundStyle(.secondary)
          }
        }

        Toggle(isOn: autoDeleteReadBinding) {
          VStack(alignment: .leading, spacing: 4) {
            Text(String(localized: "settings.offline.auto_delete_read"))
            Text(String(localized: "settings.offline.auto_delete_read.message"))
              .font(.caption)
              .foregroundStyle(.secondary)
          }
        }
      }

      Section(header: Text("Reading Progress")) {
        VStack(alignment: .leading, spacing: 8) {
          Picker("Record Progress After", selection: $progressRecordingThreshold) {
            ForEach([0, 1, 3, 5, 10], id: \.self) { value in
              Text(progressRecordingThresholdLabel(for: value)).tag(value)
            }
          }
          .pickerStyle(.menu)
          Text(
            "Unread and finished books record reading progress only after you turn this many pages. Books in progress record every page you turn."
          )
          .font(.caption)
          .foregroundColor(.secondary)
        }
      }

      Section(header: Text(String(localized: "Read Lists"))) {
        SettingsReadListContinuationToggle()
      }

      Section(header: Text("Keyboard")) {
        Toggle(isOn: $showKeyboardHelpOverlay) {
          VStack(alignment: .leading, spacing: 4) {
            Text("Auto-Show Keyboard Help")
            Text("Briefly show keyboard shortcuts when opening the reader")
              .font(.caption)
              .foregroundStyle(.secondary)
          }
        }

        Picker(selection: $spaceKeyAction) {
          ForEach(SpaceKeyAction.allCases) { action in
            Text(action.displayName).tag(action)
          }
        } label: {
          VStack(alignment: .leading, spacing: 4) {
            Text(String(localized: "reader.spaceKeyAction.title"))
            Text(String(localized: "reader.spaceKeyAction.caption"))
              .font(.caption)
              .foregroundStyle(.secondary)
          }
        }
        .pickerStyle(.menu)
      }

      #if os(iOS)
        Section(header: Text("Controls")) {
          Toggle(isOn: $volumeButtonPageTurnEnabled) {
            VStack(alignment: .leading, spacing: 4) {
              Text("Turn Pages with Volume Buttons")
              Text(
                "Use volume up for the next page and volume down for the previous page. System volume is kept within 1% to 99% while reading."
              )
              .font(.caption)
              .foregroundStyle(.secondary)
            }
          }
        }

        if PlatformHelper.isPad {
          Section(header: Text(String(localized: "reader.pencil.section"))) {
            Toggle(isOn: $pencilSqueezeEnabled) {
              VStack(alignment: .leading, spacing: 4) {
                Text(String(localized: "reader.pencilSqueeze.title"))
                Text(String(localized: "reader.pencilSqueeze.caption"))
                  .font(.caption)
                  .foregroundStyle(.secondary)
              }
            }

            if pencilSqueezeEnabled {
              pencilActionPicker(
                title: String(localized: "reader.pencilSqueeze.single"),
                selection: $pencilSqueezeSingleAction
              )
              pencilActionPicker(
                title: String(localized: "reader.pencilSqueeze.double"),
                selection: $pencilSqueezeDoubleAction
              )
              pencilActionPicker(
                title: String(localized: "reader.pencilSqueeze.long"),
                selection: $pencilSqueezeLongAction
              )
            }

            Toggle(isOn: $pencilDoubleTapEnabled) {
              VStack(alignment: .leading, spacing: 4) {
                Text(String(localized: "reader.pencilDoubleTap.title"))
                Text(String(localized: "reader.pencilDoubleTap.caption"))
                  .font(.caption)
                  .foregroundStyle(.secondary)
              }
            }

            if pencilDoubleTapEnabled {
              pencilActionPicker(
                title: String(localized: "reader.pencilDoubleTap.action"),
                selection: $pencilDoubleTapAction
              )
            }

            Text(String(localized: "reader.pencil.footer"))
              .font(.caption)
              .foregroundStyle(.secondary)
          }
          .animation(.appCurve(), value: pencilSqueezeEnabled)
          .animation(.appCurve(), value: pencilDoubleTapEnabled)
        }
      #endif

      Section(header: Text(String(localized: "Screen"))) {
        #if os(macOS)
          Toggle(isOn: $autoFullscreenOnOpen) {
            VStack(alignment: .leading, spacing: 4) {
              Text("Auto Full Screen on Open")
              Text(String(localized: "Automatically enter full screen when opening the reader"))
                .font(.caption)
                .foregroundStyle(.secondary)
            }
          }
        #endif

        #if os(iOS) || os(tvOS)
          Toggle(isOn: $keepScreenAwakeWhileReading) {
            VStack(alignment: .leading, spacing: 4) {
              Text(String(localized: "Keep Screen Awake While Reading"))
              Text(String(localized: "Prevents the screen from dimming or locking while a reader is open."))
                .font(.caption)
                .foregroundStyle(.secondary)
            }
          }
        #endif
      }

      #if os(iOS)
        Section(header: Text("Live Activities")) {
          Toggle(isOn: $enableReaderLiveActivity) {
            VStack(alignment: .leading, spacing: 4) {
              Text("Reader Live Activity")
              Text("Show reader progress on the Lock Screen and in Dynamic Island.")
                .font(.caption)
                .foregroundStyle(.secondary)
            }
          }
        }
      #endif
    }
    .formStyle(.grouped)
    .platformNavigationTitle(SettingsSection.reading.title)
    .alert(
      String(localized: "settings.offline.auto_delete_read"),
      isPresented: $showingAutoDeleteAlert
    ) {
      Button(String(localized: "Cancel"), role: .cancel) {}
      Button(String(localized: "Confirm"), role: .destructive) {
        withAnimation {
          autoDeleteRead = true
        }
        ErrorManager.shared.notify(
          message: String(localized: "notification.offline.autoDeleteReadEnabled")
        )
      }
    } message: {
      Text(String(localized: "settings.offline.auto_delete_read.message"))
    }
  }

  private func progressRecordingThresholdLabel(for value: Int) -> String {
    if value == 0 { return String(localized: "Immediately") }
    if value == 1 { return String(localized: "1 page") }
    return String(localized: "\(value) pages")
  }

  #if os(iOS)
    @ViewBuilder
    private func pencilActionPicker(
      title: String,
      selection: Binding<ReaderPencilAction>
    ) -> some View {
      Picker(selection: selection) {
        ForEach(ReaderPencilAction.allCases) { action in
          Text(action.displayName).tag(action)
        }
      } label: {
        Text(title)
      }
      .pickerStyle(.menu)
    }
  #endif
}
