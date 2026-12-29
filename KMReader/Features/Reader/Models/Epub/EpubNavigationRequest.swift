import Foundation

struct EpubNavigationRequest: Equatable {
  let id: UUID
  let chapterIndex: Int
  let destination: EpubNavigationDestination
  let origin: EpubPositionOrigin
  let departure: EpubReadingPosition?
  /// Pushes `departure` onto the return stack on a measured content landing that moved,
  /// for destinations whose page is unknown until layout (same-chapter fragments).
  let recordsReturnOnLanding: Bool

  init(
    id: UUID, chapterIndex: Int, destination: EpubNavigationDestination, origin: EpubPositionOrigin = .layout,
    departure: EpubReadingPosition? = nil, recordsReturnOnLanding: Bool = false
  ) {
    self.id = id
    self.chapterIndex = chapterIndex
    self.destination = destination
    self.origin = origin
    self.departure = departure
    self.recordsReturnOnLanding = recordsReturnOnLanding
  }
}
