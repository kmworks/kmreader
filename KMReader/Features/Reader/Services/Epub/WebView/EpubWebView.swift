#if os(iOS) || os(macOS)
  import WebKit

  class EpubWebView: WKWebView, WKScriptMessageHandler {
    private var pendingInput: ReaderNavigationAction?
    private var documentInput: ReaderNavigationAction?
    private var activation: EpubLinkActivation?
    var wheelInput: ReaderNavigationAction? { nil }

    static func link(_ url: URL, in webView: WKWebView) -> EpubLinkActivation {
      let reader = webView as? EpubWebView
      defer { reader?.activation = nil }
      guard let activation = reader?.activation, activation.url == url else {
        return EpubLinkActivation(url: url, input: nil)
      }
      return activation
    }

    func scrollOrigin(for metrics: [String: Any]) -> EpubPositionOrigin {
      guard metrics["type"] as? String == "navigation", let id = metrics["inputID"] as? String else { return .layout }
      if let documentInput, documentInput.id.uuidString == id { return .navigation(documentInput) }
      if let wheelInput, wheelInput.id.uuidString == id { return .navigation(wheelInput) }
      return .layout
    }

    static func resetDocumentScripts(in controller: WKUserContentController) {
      controller.removeAllUserScripts()
      installInput(in: controller)
    }

    // Dispatch the identity before WebKit receives the native event. The next
    // down replaces an unclaimed input, including one delivered to a subframe.
    private func capture(_ action: ReaderNavigationAction, pointer isPointer: Bool) {
      evaluateJavaScript(
        "window.readerInput?.(\(isPointer), '\(action.id.uuidString)')", in: nil, in: .defaultClient
      ) { [weak self] result in
        guard case .success(let id) = result, id as? String == action.id.uuidString else { return }
        self?.pendingInput = action
      }
    }

    private static func installInput(in controller: WKUserContentController) {
      let source = """
        (() => {
          const send = value => window.webkit.messageHandlers.readerInput.postMessage(value);
          let pending, activation;
          window.readerInput = (isPointer, id) => {
            pending = { isPointer, id };
            return id;
          };
          const claim = (isPointer, scrollKey) => {
            const id = pending?.isPointer === isPointer ? pending.id : null;
            pending = null;
            if (id && scrollKey) {
              // Let the previous frame flush before the native owner changes.
              window.dispatchEvent(new CustomEvent('kmreaderScrollInput', { detail: id + ':' + scrollKey }));
            }
            send(id ? { down: id } : null);
            return id;
          };
          send(null);
          window.addEventListener('pointerdown', event => {
            if (!event.isTrusted || !event.isPrimary || event.button !== 0) return;
            activation = claim(true, event.pointerType === 'mouse' ? 'mouse' : null);
          }, true);
          window.addEventListener('keydown', event => {
            if (!event.isTrusted || event.repeat) return;
            const moves = ['ArrowUp', 'ArrowDown', 'PageUp', 'PageDown', 'Home', 'End', ' '].includes(event.key);
            const id = claim(false, moves ? event.key : null);
            activation = event.key === 'Enter' ? id : null;
          }, true);
          window.addEventListener('pointercancel', () => { activation = null; }, true);
          window.addEventListener('click', event => {
            const link = event.isTrusted && event.target.closest?.('a[href], area[href]');
            send(link && activation ? { id: activation, url: link.href } : null);
            activation = null;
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
      controller.add(WeakWKScriptMessageHandler(delegate: self), contentWorld: .defaultClient, name: "readerInput")
      Self.installInput(in: controller)
      #if os(iOS)
        let input = EpubInputRecognizer()
        input.onPointer = { [weak self] action in self?.capture(action, pointer: true) }
        input.onKey = { [weak self] action in self?.capture(action, pointer: false) }
        addGestureRecognizer(input)
      #endif
    }

    required init?(coder: NSCoder) { nil }

    func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
      activation = nil
      guard message.frameInfo.isMainFrame else { return }
      guard let body = message.body as? [String: String] else {
        documentInput = nil
        return
      }
      if let id = body["down"] {
        documentInput = pendingInput?.id.uuidString == id ? pendingInput : nil
        pendingInput = nil
        return
      }
      guard let href = body["url"], let url = URL(string: href), let id = body["id"],
        let action = documentInput, action.id.uuidString == id
      else { return }
      activation = EpubLinkActivation(url: url, input: action)
    }

    #if os(macOS)
      override func mouseDown(with event: NSEvent) {
        capture(ReaderNavigationAction(), pointer: true)
        super.mouseDown(with: event)
      }

      override func keyDown(with event: NSEvent) {
        if !event.isARepeat { capture(ReaderNavigationAction(), pointer: false) }
        super.keyDown(with: event)
      }
    #endif
  }
#endif
