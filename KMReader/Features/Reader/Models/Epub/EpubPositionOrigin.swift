/// A renderer may measure a new page for the same text without any reading action.
enum EpubPositionOrigin: Equatable {
  case layout
  case navigation(ReaderNavigationAction)
  case remoteChoice

  static var input: Self { .navigation(ReaderNavigationAction()) }
}
