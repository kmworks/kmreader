//
// CustomHeadersEditorView.swift
//

import SwiftUI

/// Editor for the custom HTTP headers of one server address. Values are
/// masked; reserved or malformed names are flagged inline and dropped on
/// save by `CustomHTTPHeader.normalized`.
struct CustomHeadersEditorView: View {
  @Binding var headers: [CustomHTTPHeader]
  var showsTitle: Bool = true

  var body: some View {
    VStack(alignment: .leading, spacing: 8) {
      if showsTitle && !headers.isEmpty {
        Text(String(localized: "Custom Headers"))
          .font(.caption)
          .foregroundStyle(.secondary)
      }

      ForEach($headers) { $header in
        VStack(alignment: .leading, spacing: 4) {
          HStack(spacing: 8) {
            TextField(String(localized: "Header Name"), text: $header.name)
              #if os(iOS) || os(tvOS)
                .textInputAutocapitalization(.never)
              #endif
              .autocorrectionDisabled()

            SecureField(String(localized: "Header Value"), text: $header.value)
              .textContentType(.password)
              #if os(iOS) || os(tvOS)
                .textInputAutocapitalization(.never)
              #endif
              .autocorrectionDisabled()

            Button(role: .destructive) {
              removeHeader(header.id)
            } label: {
              Image(systemName: "minus.circle.fill")
                .foregroundStyle(.red)
                .contentShape(Rectangle())
            }
            .adaptiveButtonStyle(.borderless)
            .accessibilityLabel(String(localized: "Remove Header"))
          }

          if header.isReserved {
            Text(
              String(
                localized: "This header is set by KMReader and cannot be overridden."
              )
            )
            .font(.caption)
            .foregroundStyle(.orange)
          } else if !header.trimmedName.isEmpty && !header.hasValidName {
            Text(String(localized: "This is not a valid header name."))
              .font(.caption)
              .foregroundStyle(.orange)
          } else if !header.hasValidValue {
            Text(String(localized: "Header values cannot contain line breaks or control characters."))
              .font(.caption)
              .foregroundStyle(.orange)
          }
        }
      }

      Button {
        withAnimation {
          headers.append(CustomHTTPHeader())
        }
      } label: {
        Label(String(localized: "Add Header"), systemImage: "plus.circle")
          .font(.caption)
      }
      .adaptiveButtonStyle(.borderless)
    }
  }

  private func removeHeader(_ id: UUID) {
    withAnimation {
      headers.removeAll { $0.id == id }
    }
  }
}
