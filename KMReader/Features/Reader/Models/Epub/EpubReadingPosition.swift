/// Chapter-relative coordinates remain meaningful as other chapters are measured.
struct EpubReadingPosition: Equatable {
  let chapterIndex: Int
  let pageIndex: Int
}
