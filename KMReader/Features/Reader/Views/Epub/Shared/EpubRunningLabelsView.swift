#if os(iOS)
  import UIKit

  /// Running header/footer drawn inside the EPUB page surface.
  ///
  /// The header band sits between the frozen top chrome padding and the text
  /// container, and the footer band between the text container and the frozen
  /// bottom chrome padding. Because the view lives inside the page hierarchy,
  /// page curl snapshots, backside mirrors, and cover slots carry it with the page.
  final class EpubRunningLabelsView: UIView {
    private let headerBand = UIView()
    private let footerBand = UIView()
    private let headerStack = UIStackView()
    private let footerStack = UIStackView()
    private let headerLabels = [UILabel(), UILabel(), UILabel()]
    private let footerLabels = [UILabel(), UILabel(), UILabel()]
    private let progressTrack = UIView()
    private let progressFill = UIView()
    private var current: EpubRunningLabels?

    private var headerTopConstraint: NSLayoutConstraint!
    private var footerBottomConstraint: NSLayoutConstraint!

    private init() {
      super.init(frame: .zero)
      isUserInteractionEnabled = false
      backgroundColor = .clear

      for band in [headerBand, footerBand] {
        band.backgroundColor = .clear
        band.isUserInteractionEnabled = false
        band.translatesAutoresizingMaskIntoConstraints = false
        addSubview(band)
      }

      configureStack(headerStack, in: headerBand)
      configureStack(footerStack, in: footerBand)
      configureLabels(headerLabels, textStyle: .footnote, monospacedFromIndex: nil)
      configureLabels(footerLabels, textStyle: .caption1, monospacedFromIndex: 1)

      progressTrack.layer.cornerRadius = 1.5
      progressTrack.clipsToBounds = true
      progressTrack.isHidden = true
      progressFill.layer.cornerRadius = 1.5
      progressTrack.translatesAutoresizingMaskIntoConstraints = false
      progressTrack.addSubview(progressFill)
      footerBand.addSubview(progressTrack)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
      fatalError("init(coder:) has not been implemented")
    }

    /// Installs the labels view in `parent` and anchors its bands between
    /// `container` (the text viewport) and the frozen chrome padding edges.
    @discardableResult
    static func install(
      in parent: UIView,
      container: UIView
    ) -> EpubRunningLabelsView {
      let labelsView = EpubRunningLabelsView()
      labelsView.translatesAutoresizingMaskIntoConstraints = false
      parent.addSubview(labelsView)

      let headerTop = labelsView.headerBand.topAnchor.constraint(equalTo: parent.topAnchor)
      let footerBottom = labelsView.footerBand.bottomAnchor.constraint(equalTo: parent.bottomAnchor)
      labelsView.headerTopConstraint = headerTop
      labelsView.footerBottomConstraint = footerBottom

      let horizontalPadding: CGFloat = 16
      NSLayoutConstraint.activate([
        labelsView.topAnchor.constraint(equalTo: parent.topAnchor),
        labelsView.leadingAnchor.constraint(equalTo: parent.leadingAnchor),
        labelsView.trailingAnchor.constraint(equalTo: parent.trailingAnchor),
        labelsView.bottomAnchor.constraint(equalTo: parent.bottomAnchor),

        headerTop,
        labelsView.headerBand.leadingAnchor.constraint(equalTo: container.leadingAnchor),
        labelsView.headerBand.trailingAnchor.constraint(equalTo: container.trailingAnchor),
        labelsView.headerBand.bottomAnchor.constraint(equalTo: container.topAnchor),

        labelsView.footerBand.topAnchor.constraint(equalTo: container.bottomAnchor),
        footerBottom,
        labelsView.footerBand.leadingAnchor.constraint(equalTo: container.leadingAnchor),
        labelsView.footerBand.trailingAnchor.constraint(equalTo: container.trailingAnchor),

        labelsView.progressTrack.leadingAnchor.constraint(
          equalTo: labelsView.footerBand.leadingAnchor, constant: horizontalPadding),
        labelsView.progressTrack.trailingAnchor.constraint(
          equalTo: labelsView.footerBand.trailingAnchor, constant: -horizontalPadding),
        labelsView.progressTrack.topAnchor.constraint(equalTo: labelsView.footerStack.bottomAnchor, constant: 7),
        labelsView.progressTrack.heightAnchor.constraint(equalToConstant: 3),
      ])
      return labelsView
    }

    override func layoutSubviews() {
      super.layoutSubviews()
      let progress = CGFloat(min(max(current?.progress ?? 0, 0), 1))
      let width = progressTrack.bounds.width * progress
      let x = current?.isRTL == true ? progressTrack.bounds.width - width : 0
      progressFill.frame = CGRect(x: x, y: 0, width: width, height: progressTrack.bounds.height)
    }

    func apply(_ labels: EpubRunningLabels) {
      guard labels != current else { return }
      current = labels

      applyTexts(
        [labels.headerLeading, labels.headerCenter, labels.headerTrailing],
        to: headerLabels,
        in: headerStack
      )
      applyTexts(
        [labels.footerLeading, labels.footerCenter, labels.footerTrailing],
        to: footerLabels,
        in: footerStack
      )
      for label in headerLabels + footerLabels {
        label.textColor = labels.tintColor.withAlphaComponent(0.6)
      }

      progressTrack.isHidden = !labels.showsProgressBar || labels.progress == nil
      progressTrack.backgroundColor = labels.tintColor.withAlphaComponent(0.18)
      progressFill.backgroundColor = labels.tintColor.withAlphaComponent(0.85)
      headerTopConstraint?.constant = labels.headerTopPadding
      footerBottomConstraint?.constant = -labels.footerBottomPadding
      setNeedsLayout()
    }

    private func configureStack(_ stack: UIStackView, in band: UIView) {
      stack.axis = .horizontal
      stack.spacing = 8
      stack.distribution = .fillEqually
      stack.alignment = .center
      stack.translatesAutoresizingMaskIntoConstraints = false
      band.addSubview(stack)

      let horizontalPadding: CGFloat = 16
      // Bands are 8pt tall until bar heights are measured, and accessibility
      // font sizes can exceed the margin; never fight centerY at required priority.
      let topBound = stack.topAnchor.constraint(greaterThanOrEqualTo: band.topAnchor)
      let bottomBound = stack.bottomAnchor.constraint(lessThanOrEqualTo: band.bottomAnchor)
      topBound.priority = .defaultHigh
      bottomBound.priority = .defaultHigh
      NSLayoutConstraint.activate([
        stack.leadingAnchor.constraint(equalTo: band.leadingAnchor, constant: horizontalPadding),
        stack.trailingAnchor.constraint(equalTo: band.trailingAnchor, constant: -horizontalPadding),
        stack.centerYAnchor.constraint(equalTo: band.centerYAnchor),
        topBound,
        bottomBound,
      ])
    }

    private func configureLabels(
      _ labels: [UILabel],
      textStyle: UIFont.TextStyle,
      monospacedFromIndex: Int?
    ) {
      let alignments: [NSTextAlignment] = [.left, .center, .right]
      // preferredFont's pointSize already includes the current Dynamic Type
      // multiplier; monospaced digits must start from the default-category size.
      let defaultTraits = UITraitCollection(preferredContentSizeCategory: .large)
      let defaultPointSize = UIFont.preferredFont(forTextStyle: textStyle, compatibleWith: defaultTraits).pointSize
      for (index, label) in labels.enumerated() {
        if let monospacedFromIndex, index >= monospacedFromIndex {
          label.font = UIFontMetrics(forTextStyle: textStyle).scaledFont(
            for: UIFont.monospacedDigitSystemFont(ofSize: defaultPointSize, weight: .regular))
        } else {
          label.font = UIFont.preferredFont(forTextStyle: textStyle)
        }
        label.adjustsFontForContentSizeCategory = true
        label.textAlignment = alignments[index]
        label.lineBreakMode = .byTruncatingTail
        label.numberOfLines = 1
        label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
      }
    }

    // Populated slots split the band evenly like the previous SwiftUI HStack;
    // removing empty slots avoids UIStackView's hidden-arranged-subview bugs.
    private func applyTexts(_ texts: [String?], to labels: [UILabel], in stack: UIStackView) {
      for (index, label) in labels.enumerated() {
        let text = texts[index]
        label.text = text
        let isArranged = stack.arrangedSubviews.contains(label)
        if text != nil && !isArranged {
          let rank = labels[..<index].filter { stack.arrangedSubviews.contains($0) }.count
          stack.insertArrangedSubview(label, at: rank)
        } else if text == nil && isArranged {
          stack.removeArrangedSubview(label)
          label.removeFromSuperview()
        }
      }
    }
  }
#endif
