//
//  EpubReaderSettingsView.swift
//

#if os(iOS)
  import SwiftUI

  struct EpubReaderSettingsView: View {
    let inSheet: Bool

    init(inSheet: Bool = false) {
      self.inSheet = inSheet
    }

    @AppStorage("epubRenderingEngine") private var renderingEngine: EpubRenderingEngine = .coreText
    @AppStorage("epubFlowStyle") private var flowStyle: EpubFlowStyle = .paged
    @AppStorage("epubTapScrollPercentage") private var tapScrollPercentage: Double = AppConfig.epubTapScrollPercentage
    @AppStorage("epubPageTransitionStyle") private var epubPageTransitionStyle: PageTransitionStyle = .scroll
    @AppStorage("refreshPageGhosting") private var refreshPageGhosting: Bool = true
    @AppStorage("animateEpubTapTurns") private var animateEpubTapTurns: Bool = AppConfig.animateEpubTapTurns
    @AppStorage("epubShowsStatusBarWhileReading") private var epubShowsStatusBarWhileReading: Bool = false
    @AppStorage("epubOverlayPreferences") private var epubOverlayPreferences: EpubOverlayPreferences = AppConfig
      .epubOverlayPreferences
    @AppStorage("epubTapZoneMode") private var epubTapZoneMode: TapZoneMode = AppConfig.epubTapZoneMode
    @AppStorage("epubTapZoneInversionMode") private var epubTapZoneInversionMode: TapZoneInversionMode = AppConfig
      .epubTapZoneInversionMode

    var body: some View {
      if inSheet {
        SheetView(
          title: String(localized: "EPUB Settings"),
          size: .large,
          applyFormStyle: true
        ) {
          settingsForm
        }
        .presentationDragIndicator(.visible)
      } else {
        settingsForm
          .platformNavigationTitle(String(localized: "EPUB Settings"))
      }
    }

    private var settingsForm: some View {
      Form { settingsSections }
        .formStyle(.grouped)
        .animation(.appCurve(0.2), value: flowStyle)
    }

    @ViewBuilder
    private var settingsSections: some View {
      Section(String(localized: "Rendering Engine")) {
        Picker(String(localized: "Rendering Engine"), selection: $renderingEngine) {
          ForEach(EpubRenderingEngine.allCases) { engine in
            Text(engine.displayName).tag(engine)
          }
        }
        .pickerStyle(.menu)
      }

      Section(String(localized: "Page Turn")) {
        Picker(String(localized: "epub.reading_flow"), selection: $flowStyle) {
          ForEach(EpubFlowStyle.allCases) { style in Text(style.displayName).tag(style) }
        }
        .pickerStyle(.menu)

        Toggle(isOn: $animateEpubTapTurns) {
          VStack(alignment: .leading, spacing: 4) {
            Text("Animate Page Turns")
            if !inSheet {
              Text("Use animation when tapping zones to turn pages")
                .font(.caption)
                .foregroundStyle(.secondary)
            }
          }
        }

        if flowStyle.isPaged {
          VStack(alignment: .leading, spacing: 8) {
            Picker(String(localized: "Page Transition Style"), selection: $epubPageTransitionStyle) {
              ForEach(PageTransitionStyle.epubAvailableCases, id: \.self) { style in Text(style.displayName).tag(style)
              }
            }
            .pickerStyle(.menu)
            if !inSheet {
              Text(epubPageTransitionStyle.description)
                .font(.caption)
                .foregroundStyle(.secondary)
            }
          }
        }

        if flowStyle.isPaged && epubPageTransitionStyle == .refresh {
          Toggle(isOn: $refreshPageGhosting) {
            VStack(alignment: .leading, spacing: 4) {
              Text("Ripple Ghosting")
              if !inSheet {
                Text("Tint the sweeping edge gray, like the residue left while the page refreshes")
                  .font(.caption)
                  .foregroundStyle(.secondary)
              }
            }
          }
        }

        if flowStyle == .scrolled {
          VStack(alignment: .leading, spacing: 8) {
            HStack {
              Text(String(localized: "epub.scrolled.tap_scroll_height"))
              Spacer()
              Text(tapScrollPercentage / 100, format: .percent.precision(.fractionLength(0)))
                .foregroundStyle(.secondary)
            }
            Slider(value: $tapScrollPercentage, in: 25...100, step: 5)
            if !inSheet {
              Text(String(localized: "epub.scrolled.tap_scroll_height.description"))
                .font(.caption)
                .foregroundStyle(.secondary)
            }
          }
        }
      }

      Section(String(localized: "Tap Zones")) {
        VStack(alignment: .leading, spacing: 8) {
          TapZoneModePicker(
            selection: $epubTapZoneMode,
            tapZoneInversionMode: epubTapZoneInversionMode,
            readingDirection: flowStyle.isPaged ? .ltr : .vertical
          )
          if !inSheet {
            Text("Choose how tap zones are laid out")
              .font(.caption)
              .foregroundStyle(.secondary)
          }
        }

        if !epubTapZoneMode.isDisabled {
          VStack(alignment: .leading, spacing: 8) {
            Picker("Tap Zone Mirroring", selection: $epubTapZoneInversionMode) {
              ForEach(TapZoneInversionMode.allCases, id: \.self) { mode in Text(mode.displayName).tag(mode) }
            }
            .pickerStyle(.menu)
            if !inSheet {
              Text("Mirror left and right tap zones manually or automatically for RTL reading")
                .font(.caption)
                .foregroundStyle(.secondary)
            }
          }
        }
      }

      Section(String(localized: "Reader Overlay")) {
        Toggle(isOn: $epubShowsStatusBarWhileReading) {
          VStack(alignment: .leading, spacing: 4) {
            Text(String(localized: "Show Status Bar While Reading"))
            if !inSheet {
              Text(String(localized: "Keep time and battery visible when controls are hidden."))
                .font(.caption)
                .foregroundStyle(.secondary)
            }
          }
        }
      }

      EpubOverlayPreferencesEditor(preferences: $epubOverlayPreferences)
    }
  }
#endif
