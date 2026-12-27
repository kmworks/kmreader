/// Browsing can use a newer cached row. A scan deriving a marker or membership
/// from its response must account for every row in that response.
nonisolated struct CatalogBookMerge: Sendable {
  var pending = Set<String>()
  var superseded = Set<String>()

  func requireCurrent() throws {
    guard superseded.isEmpty else { throw CatalogSnapshot.Invalidated() }
  }
}
