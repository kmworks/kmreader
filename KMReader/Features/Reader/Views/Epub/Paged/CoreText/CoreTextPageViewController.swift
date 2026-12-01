#if os(iOS)
  import UIKit
  import YueduCoreText

  @MainActor
  final class CoreTextPageViewController: UIViewController {
    let pageIndex: Int
    let linkRegions: LinkInteractionRegionSet

    private let displayList: DisplayList
    private let searchRange: NSRange?
    private let theme: ReaderTheme

    init(
      pageIndex: Int, displayList: DisplayList, linkRegions: LinkInteractionRegionSet, theme: ReaderTheme,
      searchRange: NSRange? = nil
    ) {
      self.pageIndex = pageIndex
      self.displayList = displayList
      self.linkRegions = linkRegions
      self.theme = theme
      self.searchRange = searchRange
      super.init(nibName: nil, bundle: nil)
    }

    required init?(coder: NSCoder) {
      fatalError("init(coder:) has not been implemented")
    }

    override func loadView() {
      let contentView = CoreTextDisplayListView()
      contentView.backgroundColor = theme.uiColorBackground
      contentView.displayList = displayList
      contentView.searchRange = searchRange
      view = contentView
    }
  }
#endif
