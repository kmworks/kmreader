/// The coverage travels with the rows, including an empty result.
nonisolated struct SeriesMembership: Sendable {
  let scope: SeriesMembershipScope
  let statuses: [String: [String: ReadStatus]]

  func readingCounts(seriesId: String, pending: [String: ReadStatus]) -> SeriesReadingCounts? {
    guard let members = statuses[seriesId] else { return nil }
    switch scope {
    case .manual:
      return nil
    case .catalog:
      break
    case .reading(let complete):
      guard pending.isEmpty || complete.contains(seriesId) else { return nil }
    }
    var counts = SeriesReadingCounts()
    for (id, status) in members { counts.add(pending[id] ?? status) }
    return counts
  }
}
