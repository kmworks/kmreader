//
// ServerFontsSheet.swift
//
//

#if os(iOS)
  import SwiftUI

  struct ServerFontsSheet: View {
    let existingFonts: [CustomFontDisplayItem]
    var onFontsChanged: (() -> Void)? = nil

    @State private var families: [String] = []
    @State private var isLoading = false
    @State private var loadError: String?
    @State private var importingFamily: String?
    @State private var importedFamilies: Set<String> = []
    @State private var importError: String?

    var body: some View {
      SheetView(title: String(localized: "Server Fonts"), size: .large, applyFormStyle: true) {
        Form {
          if let importError {
            Section {
              Label(importError, systemImage: AppIcon.loadError)
                .font(.caption)
                .foregroundStyle(.red)
            }
          }

          if isLoading && families.isEmpty {
            Section {
              HStack {
                Spacer()
                ProgressView()
                Spacer()
              }
            }
          } else if let loadError {
            ContentUnavailableView {
              Label(String(localized: "Failed to Load Server Fonts"), systemImage: AppIcon.loadError)
            } description: {
              Text(loadError)
            } actions: {
              Button(String(localized: "Retry")) {
                Task { await loadFamilies() }
              }
              .adaptiveButtonStyle(.bordered)
            }
          } else if families.isEmpty {
            ContentUnavailableView {
              Label(String(localized: "No Server Fonts"), systemImage: "textformat")
            } description: {
              Text(String(localized: "Add font folders under your Komga server's fonts directory to import them here."))
            }
          } else {
            Section {
              ForEach(families, id: \.self) { family in
                serverFontRow(family)
              }
            } footer: {
              Text(String(localized: "Imports .ttf or .otf fonts from your server into Custom Fonts on this device."))
            }
          }
        }
      }
      .task {
        await loadFamilies()
      }
    }

    @ViewBuilder
    private func serverFontRow(_ family: String) -> some View {
      let imported = isImported(family)
      let isImporting = importingFamily == family
      Button {
        importFamily(family)
      } label: {
        HStack(spacing: 12) {
          Text(family)
            .foregroundStyle(.primary)
          Spacer()
          if isImporting {
            ProgressView()
              .controlSize(.small)
          } else if imported {
            Label(String(localized: "Imported"), systemImage: AppIcon.confirm)
              .font(.caption)
              .foregroundStyle(.secondary)
          } else {
            Label(String(localized: "Import"), systemImage: AppIcon.download)
              .font(.caption)
          }
        }
      }
      .disabled(imported || importingFamily != nil)
    }

    private func isImported(_ family: String) -> Bool {
      if importedFamilies.contains(family) { return true }
      let prefix = ServerFontService.storagePrefix(for: family)
      return existingFonts.contains { $0.fileName?.hasPrefix(prefix) == true }
    }

    private func loadFamilies() async {
      isLoading = true
      loadError = nil
      defer { isLoading = false }
      do {
        families = try await ServerFontService.fetchFamilies()
      } catch {
        loadError = ErrorManager.shared.handleError(error)
      }
    }

    private func importFamily(_ family: String) {
      guard importingFamily == nil else { return }
      importingFamily = family
      importError = nil
      Task {
        defer { importingFamily = nil }
        do {
          let downloaded = try await ServerFontService.downloadPreferredFontFile(for: family)
          defer { try? FileManager.default.removeItem(at: downloaded.cleanupDirectory) }
          let storedFileName = ServerFontService.storagePrefix(for: family) + downloaded.fileName
          let imported = try await CustomFontImporter.importFont(
            from: downloaded.temporaryURL,
            destinationFileName: storedFileName
          )
          importedFamilies.insert(family)
          FontProvider.refresh()
          onFontsChanged?()
          ErrorManager.shared.notify(
            message: String(localized: "notification.font.imported \(imported.name)")
          )
        } catch {
          importError = ErrorManager.shared.handleError(error)
        }
      }
    }
  }
#endif
