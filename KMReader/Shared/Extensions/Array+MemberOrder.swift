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
    var placed = Set<Element>()
    let orderedMembers = order.filter { members.contains($0) && placed.insert($0).inserted }
    return orderedMembers + filter { !placed.contains($0) }
  }
}
