/// A renderer may measure a new page for the same text without any reading action.
enum EpubPositionOrigin {
  case layout
  case navigation
  case remoteChoice
}
