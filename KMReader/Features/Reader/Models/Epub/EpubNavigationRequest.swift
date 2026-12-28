import Foundation

struct EpubNavigationRequest: Equatable {
  let id: UUID
  let chapterIndex: Int
  let destination: EpubNavigationDestination
  let origin: EpubPositionOrigin
  let departure: EpubReadingPosition?

  init(
    id: UUID, chapterIndex: Int, destination: EpubNavigationDestination, origin: EpubPositionOrigin = .layout,
    departure: EpubReadingPosition? = nil
  ) {
    self.id = id
    self.chapterIndex = chapterIndex
    self.destination = destination
    self.origin = origin
    self.departure = departure
  }
}
