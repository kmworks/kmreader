import Foundation

/// How the native cover deck reveals the adjacent page during a turn.
enum CoverTransitionKind: Equatable, Sendable {
  /// The page slides over its neighbor.
  case slide
  /// The incoming page cross-fades in place.
  case fade
  /// The incoming page is swept in from one edge behind a soft, Kindle-style refresh band,
  /// optionally trailing a faint gray ghost.
  case refresh(ghosting: Bool)

  init(style: PageTransitionStyle, refreshGhosting: Bool) {
    switch style {
    case .fade: self = .fade
    case .refresh: self = .refresh(ghosting: refreshGhosting)
    case .scroll, .cover, .pageCurl: self = .slide
    }
  }

  /// Fade and refresh both keep the pages in place and drive a 0...1 blend progress.
  var blendsInPlace: Bool {
    self != .slide
  }

  var isRefresh: Bool {
    if case .refresh = self { return true }
    return false
  }

  var showsRefreshGhost: Bool {
    if case .refresh(let ghosting) = self { return ghosting }
    return false
  }
}
