nonisolated enum SeriesMembershipScope: Sendable {
  case manual
  case catalog
  case reading(pending: Set<String>)

  var sort: [String]? {
    if case .catalog = self { return BookBrowseOptions().sortQueryValues }
    return nil
  }

  func includes(_ book: Book) -> Bool {
    if case .manual = self { return true }
    return !book.deleted
  }

  func search(seriesIds: Set<String>) -> BookSearch {
    let series = seriesIds.sorted().map { ["seriesId": ["operator": "is", "value": $0]] }
    let selected: [String: Any] = ["anyOf": series]
    guard case .reading(let pending) = self else { return BookSearch(condition: selected) }

    // Without unread members we cannot distinguish an unuploaded start from a removed book.
    var include: [[String: Any]] = [
      ["readStatus": ["operator": "isNot", "value": ReadStatus.unread.rawValue]]
    ]
    for id in seriesIds.intersection(pending).sorted() {
      include.append(["seriesId": ["operator": "is", "value": id]])
    }
    return BookSearch(condition: [
      "allOf": [selected, ["deleted": ["operator": "isFalse"]], ["anyOf": include]]
    ])
  }
}
