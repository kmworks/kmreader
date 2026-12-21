#if os(iOS) || os(macOS)
  import CoreGraphics
  import YueduCoreText

  /// Pairs single-column CoreText pages into full-viewport spreads so paged
  /// hosts keep one DisplayList per turn while YueduCoreText stays single-column.
  nonisolated struct CoreTextEpubSpreadBuilder: Sendable {
    let isTwoColumn: Bool
    let columnWidth: CGFloat
    let isRightToLeft: Bool

    func makeSpreads(from columns: [DisplayList]) -> [DisplayList] {
      guard isTwoColumn, columnWidth > 0 else { return columns }
      var spreads: [DisplayList] = []
      spreads.reserveCapacity((columns.count + 1) / 2)
      for index in stride(from: 0, to: columns.count, by: 2) {
        let first = columns[index]
        let second = index + 1 < columns.count ? columns[index + 1] : nil
        let leading = isRightToLeft ? second : first
        let trailing = isRightToLeft ? first : second
        var items = leading?.items ?? []
        if let trailing {
          items.append(contentsOf: trailing.items.map { offset($0, dx: columnWidth) })
        }
        spreads.append(DisplayList(items: items))
      }
      return spreads
    }

    // Only horizontal paged columns are paired, so a horizontal shift never moves the baseline.
    private func offset(_ item: DisplayItem, dx: CGFloat) -> DisplayItem {
      switch item {
      case .text(let text):
        var moved = DisplayTextItem(
          sourceRange: text.sourceRange,
          nodeID: text.nodeID,
          linkTarget: text.linkTarget,
          writingMode: text.writingMode,
          rect: PageLocalRect(rawValue: text.rect.rawValue.offsetBy(dx: dx, dy: 0)),
          baselineY: text.baselineY,
          font: text.font,
          color: text.color,
          text: text.text,
          ctLine: text.ctLine,
          sourceMapping: text.sourceMapping,
          renderedTextOverride: text.renderedTextOverride
        )
        moved.paintTransform = text.paintTransform?.offsetBy(dx: dx, dy: 0)
        return .text(moved)
      case .fill(let fill):
        var moved = DisplayFillItem(
          rect: PageLocalRect(rawValue: fill.rect.rawValue.offsetBy(dx: dx, dy: 0)),
          color: fill.color,
          cornerRadius: fill.cornerRadius,
          borderTop: fill.borderTop,
          borderBottom: fill.borderBottom,
          borderLeft: fill.borderLeft,
          borderRight: fill.borderRight,
          nodeID: fill.nodeID,
          writingMode: fill.writingMode,
          fragmentPosition: fill.fragmentPosition,
          isBackgroundPaint: fill.isBackgroundPaint,
          followsTextColor: fill.followsTextColor
        )
        moved.paintTransform = fill.paintTransform?.offsetBy(dx: dx, dy: 0)
        moved.backgroundImage = fill.backgroundImage
        moved.backgroundTiling = fill.backgroundTiling?.offsetBy(dx: dx, dy: 0)
        moved.hostDecoration = fill.hostDecoration
        return .fill(moved)
      case .image(let image):
        var moved = DisplayImageItem(
          source: image.source,
          image: image.image,
          sourceRange: image.sourceRange,
          nodeID: image.nodeID,
          linkTarget: image.linkTarget,
          writingMode: image.writingMode,
          rect: PageLocalRect(rawValue: image.rect.rawValue.offsetBy(dx: dx, dy: 0)),
          alt: image.alt,
          isBackgroundPaint: image.isBackgroundPaint
        )
        moved.paintTransform = image.paintTransform?.offsetBy(dx: dx, dy: 0)
        moved.tiling = image.tiling?.offsetBy(dx: dx, dy: 0)
        return .image(moved)
      }
    }
  }
#endif
