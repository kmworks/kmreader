//
// WebtoonScrollController.swift
//
//

@MainActor
final class WebtoonScrollController {
  weak var target: WebtoonScrollCommandHandling?

  func scroll(_ direction: WebtoonScrollDirection, input: ReaderNavigationAction) {
    target?.scroll(direction, input: input)
  }

  func clearTarget(_ target: WebtoonScrollCommandHandling) {
    guard self.target === target else { return }
    self.target = nil
  }
}
