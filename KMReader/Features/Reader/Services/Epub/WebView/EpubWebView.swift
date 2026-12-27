#if os(iOS) || os(macOS)
  import WebKit

  /// Native events can run ahead of WebKit. The document claims their actions in
  /// event order, before policy callbacks for the corresponding links.
  class EpubWebView: WKWebView, WKScriptMessageHandler {
    private var pendingPointers = [ReaderNavigationAction]()
    private var pendingKeys = [ReaderNavigationAction]()
    private var linkInput: ReaderNavigationAction?

    static func link(_ url: URL, in webView: WKWebView) -> EpubLinkActivation {
      let reader = webView as? EpubWebView
      defer { reader?.linkInput = nil }
      return EpubLinkActivation(url: url, input: reader?.linkInput)
    }

    static func resetDocumentScripts(in controller: WKUserContentController) {
      controller.removeAllUserScripts()
      installLinkInput(in: controller)
    }

    private static func installLinkInput(in controller: WKUserContentController) {
      let source = """
        (() => {
          const send = type => window.webkit.messageHandlers.readerLinkInput.postMessage(type);
          send('document');
          window.addEventListener('pointerdown', event => {
            if (event.isTrusted && event.isPrimary && event.button === 0) send('pointer');
          }, true);
          window.addEventListener('keydown', event => {
            if (event.isTrusted && event.key === 'Enter') send('key');
          }, true);
          window.addEventListener('pointercancel', () => send('cancel'), true);
          window.addEventListener('click', event => {
            if (!event.isTrusted || !event.target.closest?.('a, area')) send('cancel');
          }, true);
        })();
        """
      controller.addUserScript(
        WKUserScript(
          source: source, injectionTime: .atDocumentStart, forMainFrameOnly: true, in: .defaultClient))
    }

    override init(frame: CGRect, configuration: WKWebViewConfiguration) {
      super.init(frame: frame, configuration: configuration)
      let controller = configuration.userContentController
      controller.add(WeakWKScriptMessageHandler(delegate: self), contentWorld: .defaultClient, name: "readerLinkInput")
      Self.installLinkInput(in: controller)
      #if os(iOS)
        let input = EpubLinkInputRecognizer()
        input.onPointer = { [weak self] action in self?.pendingPointers.append(action) }
        input.onReturn = { [weak self] action in self?.pendingKeys.append(action) }
        addGestureRecognizer(input)
      #endif
    }

    required init?(coder: NSCoder) { nil }

    func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
      switch message.body as? String {
      case "document":
        pendingPointers.removeAll()
        pendingKeys.removeAll()
        linkInput = nil
      case "pointer":
        linkInput = pendingPointers.isEmpty ? nil : pendingPointers.removeFirst()
      case "key":
        linkInput = pendingKeys.isEmpty ? nil : pendingKeys.removeFirst()
      default:
        linkInput = nil
      }
    }

    #if os(macOS)
      override func mouseDown(with event: NSEvent) {
        pendingPointers.append(ReaderNavigationAction())
        super.mouseDown(with: event)
      }

      override func keyDown(with event: NSEvent) {
        if event.charactersIgnoringModifiers == "\r" || event.charactersIgnoringModifiers == "\u{3}" {
          pendingKeys.append(ReaderNavigationAction())
        }
        super.keyDown(with: event)
      }
    #endif
  }
#endif
