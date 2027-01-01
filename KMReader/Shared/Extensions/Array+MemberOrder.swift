//
// Array+MemberOrder.swift
//
//

import Foundation

extension Array where Element: Hashable {
  /// Applies `order` to these members without changing who is a member:
  /// entries that are not members are ignored, and members missing from
  /// `order` keep their relative order at the end.
  nonisolated func reordered(following order: [Element]) -> [Element] {
    let members = Set(self)
    let placed = Set(order)
    return order.filter(members.contains) + filter { !placed.contains($0) }
  }
}
