#if os(iOS)
  import UIKit

  /// Resolved running header/footer content drawn on the EPUB page surface.
  struct EpubRunningLabels: Equatable {
    var headerLeading: String?
    var headerCenter: String?
    var headerTrailing: String?
    var footerLeading: String?
    var footerCenter: String?
    var footerTrailing: String?
    var progress: Double?
    var showsProgressBar: Bool
    var tintColor: UIColor
    var headerTopPadding: CGFloat
    var footerBottomPadding: CGFloat

    static func hidden(
      tintColor: UIColor,
      headerTopPadding: CGFloat = 0,
      footerBottomPadding: CGFloat = 0
    ) -> EpubRunningLabels {
      EpubRunningLabels(
        headerLeading: nil,
        headerCenter: nil,
        headerTrailing: nil,
        footerLeading: nil,
        footerCenter: nil,
        footerTrailing: nil,
        progress: nil,
        showsProgressBar: false,
        tintColor: tintColor,
        headerTopPadding: headerTopPadding,
        footerBottomPadding: footerBottomPadding
      )
    }
  }
#endif
