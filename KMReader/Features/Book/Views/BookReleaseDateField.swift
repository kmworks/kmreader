//
// BookReleaseDateField.swift
//
//

import SwiftUI

struct BookReleaseDateField: View {
  @Binding var metadata: BookMetadataUpdate

  var body: some View {
    HStack {
      #if os(tvOS)
        TextField("Release Date (YYYY-MM-DD)", text: $metadata.releaseDate)
      #else
        DatePicker("Release Date", selection: $metadata.releaseDay, displayedComponents: .date)
          .datePickerStyle(.compact)
      #endif

      if !metadata.releaseDate.isEmpty {
        Button {
          withAnimation {
            metadata.releaseDate = ""
          }
        } label: {
          Image(systemName: "xmark.circle.fill")
            .foregroundColor(.secondary)
            .contentShape(Rectangle())
        }
        .adaptiveButtonStyle(.plain)
      }
    }
    .lockToggle(isLocked: $metadata.releaseDateLock)
    .onChange(of: metadata.releaseDate) { metadata.releaseDateLock = true }
  }
}
