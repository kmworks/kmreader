enum ReaderNavigationStep {
  case previous
  case next

  init?(key: ReaderKeyboardKey, direction: ReadingDirection) {
    switch (direction, key) {
    case (.ltr, .rightArrow), (.rtl, .leftArrow), (.vertical, .downArrow), (.webtoon, .downArrow):
      self = .next
    case (.ltr, .leftArrow), (.rtl, .rightArrow), (.vertical, .upArrow), (.webtoon, .upArrow):
      self = .previous
    default:
      return nil
    }
  }

  init(volumeUp: Bool, direction: ReadingDirection) {
    self = volumeUp == (direction != .rtl) ? .next : .previous
  }
}
