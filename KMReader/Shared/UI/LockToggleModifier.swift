//
// LockToggleModifier.swift
//
//

import SwiftUI

struct LockToggleModifier: ViewModifier {
  @Binding var isLocked: Bool
  let canLock: Bool
  let alignment: VerticalAlignment

  func body(content: Content) -> some View {
    HStack(alignment: alignment, spacing: 4) {
      Button(action: { toggle() }) {
        Image(systemName: isLocked ? "lock.circle.fill" : "lock.circle.dotted")
          .contentTransition(.symbolEffect(.replace, options: .nonRepeating))
          .foregroundColor(isLocked ? .red : .secondary)
          .contentShape(Rectangle())
      }
      .buttonStyle(.plain)
      .disabled(!isLocked && !canLock)
      .padding(.horizontal, 4)

      content
    }
  }

  private func toggle() {
    isLocked.toggle()
  }
}

extension View {
  /// - Parameter canLock: Pass `false` while the field has no value worth locking.
  ///   A field that is already locked can still be unlocked.
  func lockToggle(
    isLocked: Binding<Bool>,
    canLock: Bool = true,
    alignment: VerticalAlignment = .center
  ) -> some View {
    modifier(LockToggleModifier(isLocked: isLocked, canLock: canLock, alignment: alignment))
  }
}
