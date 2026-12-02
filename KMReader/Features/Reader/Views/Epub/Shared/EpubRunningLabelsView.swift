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

      installLabels(
        headerLabels,
        in: headerBand,
        textStyle: .footnote,
        monospacedFromIndex: nil
      )
      installLabels(
        footerLabels,
        in: footerBand,
        textStyle: .caption1,
        monospacedFromIndex: 1
      )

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
        labelsView.progressTrack.topAnchor.constraint(
          equalTo: labelsView.footerBand.centerYAnchor, constant: 9),
        labelsView.progressTrack.heightAnchor.constraint(equalToConstant: 3),
      ])
      return labelsView
    }

    override func layoutSubviews() {
      super.layoutSubviews()
      let progress = CGFloat(min(max(current?.progress ?? 0, 0), 1))
      let width = progressTrack.bounds.width * progress
      let x = effectiveUserInterfaceLayoutDirection == .rightToLeft ? progressTrack.bounds.width - width : 0
      progressFill.frame = CGRect(x: x, y: 0, width: width, height: progressTrack.bounds.height)
    }

    func apply(_ labels: EpubRunningLabels) {
      guard labels != current else { return }
      current = labels

      applyTexts(
        [labels.headerLeading, labels.headerCenter, labels.headerTrailing],
        to: headerLabels
      )
      applyTexts(
        [labels.footerLeading, labels.footerCenter, labels.footerTrailing],
        to: footerLabels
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

    private func installLabels(
      _ labels: [UILabel],
      in band: UIView,
      textStyle: UIFont.TextStyle,
      monospacedFromIndex: Int?
    ) {
      let baseFont = UIFont.preferredFont(forTextStyle: textStyle)
      let alignments: [NSTextAlignment] = [.left, .center, .right]
      let horizontalPadding: CGFloat = 16
      let columnSpacing: CGFloat = 8

      for (index, label) in labels.enumerated() {
        if let monospacedFromIndex, index >= monospacedFromIndex {
          label.font = UIFont.monospacedDigitSystemFont(ofSize: baseFont.pointSize, weight: .regular)
        } else {
          label.font = baseFont
        }
        label.textAlignment = alignments[index]
        label.lineBreakMode = .byTruncatingTail
        label.numberOfLines = 1
        label.translatesAutoresizingMaskIntoConstraints = false
        label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        band.addSubview(label)

        let columnWidth = label.widthAnchor.constraint(
          equalTo: band.widthAnchor,
          multiplier: 1.0 / 3.0,
          constant: -(horizontalPadding * 2 + columnSpacing * 2) / 3.0
        )
        NSLayoutConstraint.activate([
          label.centerYAnchor.constraint(equalTo: band.centerYAnchor),
          label.topAnchor.constraint(greaterThanOrEqualTo: band.topAnchor),
          label.bottomAnchor.constraint(lessThanOrEqualTo: band.bottomAnchor),
          columnWidth,
        ])

        switch index {
        case 0:
          label.leadingAnchor.constraint(equalTo: band.leadingAnchor, constant: horizontalPadding).isActive = true
        case 1:
          label.centerXAnchor.constraint(equalTo: band.centerXAnchor).isActive = true
        default:
          label.trailingAnchor.constraint(equalTo: band.trailingAnchor, constant: -horizontalPadding).isActive = true
        }
      }
    }

    private func applyTexts(_ texts: [String?], to labels: [UILabel]) {
      for (label, text) in zip(labels, texts) {
        label.text = text
      }
    }
  }
#endif
