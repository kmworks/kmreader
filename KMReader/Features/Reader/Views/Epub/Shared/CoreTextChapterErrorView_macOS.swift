#if os(macOS)
  import AppKit

  /// In-chapter error placeholder for the macOS CoreText EPUB engine, offering an
  /// explicit session-only switch to WebView.
  @MainActor
  final class CoreTextChapterErrorView: NSView {
    private let iconView = NSImageView()
    private let titleLabel = NSTextField(labelWithString: "")
    private let messageLabel = NSTextField(wrappingLabelWithString: "")
    private let webViewButton = NSButton(title: "", target: nil, action: nil)
    private let webViewHintLabel = NSTextField(wrappingLabelWithString: "")
    private let onUseWebView: () -> Void
    /// Plain clicks outside the "Read with WebView" button (tap zones / toggling chrome).
    var onBackgroundClick: ((CGPoint, ReaderNavigationAction) -> Void)?
    private var clickInput: ReaderNavigationAction?

    init(message: String, theme: ReaderTheme, onUseWebView: @escaping () -> Void) {
      self.onUseWebView = onUseWebView
      super.init(frame: .zero)
      wantsLayer = true

      iconView.image = NSImage(systemSymbolName: AppIcon.loadError, accessibilityDescription: nil)
      iconView.symbolConfiguration = NSImage.SymbolConfiguration(pointSize: 44, weight: .regular)
      iconView.imageScaling = .scaleProportionallyDown

      titleLabel.stringValue = String(localized: "Failed to load media")
      titleLabel.font = .preferredFont(forTextStyle: .headline)
      titleLabel.alignment = .center

      messageLabel.stringValue = message
      messageLabel.font = .preferredFont(forTextStyle: .subheadline)
      messageLabel.alignment = .center
      messageLabel.isSelectable = false

      webViewButton.title = String(localized: "Read with WebView")
      webViewButton.bezelStyle = .rounded
      webViewButton.controlSize = .large
      webViewButton.target = self
      webViewButton.action = #selector(useWebView)

      webViewHintLabel.stringValue = String(localized: "Applies until you close this book.")
      webViewHintLabel.font = .preferredFont(forTextStyle: .footnote)
      webViewHintLabel.alignment = .center

      let stack = NSStackView(views: [iconView, titleLabel, messageLabel, webViewButton, webViewHintLabel])
      stack.orientation = .vertical
      stack.alignment = .centerX
      stack.spacing = 12
      stack.setCustomSpacing(20, after: iconView)
      stack.setCustomSpacing(24, after: messageLabel)
      stack.setCustomSpacing(8, after: webViewButton)
      stack.translatesAutoresizingMaskIntoConstraints = false

      addSubview(stack)
      NSLayoutConstraint.activate([
        stack.centerXAnchor.constraint(equalTo: centerXAnchor),
        stack.centerYAnchor.constraint(equalTo: centerYAnchor),
        stack.leadingAnchor.constraint(greaterThanOrEqualTo: leadingAnchor, constant: 32),
        stack.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor, constant: -32),
        stack.topAnchor.constraint(greaterThanOrEqualTo: topAnchor, constant: 24),
        stack.bottomAnchor.constraint(lessThanOrEqualTo: bottomAnchor, constant: -24),
        messageLabel.widthAnchor.constraint(lessThanOrEqualToConstant: 420),
      ])

      applyTheme(theme)
    }

    func applyTheme(_ theme: ReaderTheme) {
      layer?.backgroundColor = theme.platformBackgroundColor.cgColor
      titleLabel.textColor = theme.platformTextColor
      let secondary = theme.platformTextColor.withAlphaComponent(0.6)
      messageLabel.textColor = secondary
      webViewHintLabel.textColor = secondary
      iconView.contentTintColor = secondary
      webViewButton.contentTintColor = theme.platformTextColor
    }

    override var isFlipped: Bool { true }

    override func mouseDown(with event: NSEvent) {
      clickInput = ReaderNavigationAction()
    }

    override func mouseUp(with event: NSEvent) {
      guard let input = clickInput else { return }
      clickInput = nil
      onBackgroundClick?(convert(event.locationInWindow, from: nil), input)
    }

    @objc private func useWebView() {
      onUseWebView()
    }

    required init?(coder: NSCoder) {
      fatalError("init(coder:) has not been implemented")
    }
  }
#endif
