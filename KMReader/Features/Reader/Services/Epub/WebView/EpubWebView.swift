#if os(iOS) || os(macOS)
  import WebKit

  class EpubWebView: WKWebView, WKScriptMessageHandler {
    private var pendingInput: ReaderNavigationAction?
    private var documentInput: ReaderNavigationAction?
    private var activation: (link: EpubLinkActivation, frame: WKFrameInfo)?
    private var scrollInput: ReaderNavigationAction?

    static func link(_ url: URL, from frame: WKFrameInfo, in webView: WKWebView) -> EpubLinkActivation {
      let reader = webView as? EpubWebView
      defer { reader?.activation = nil }
      guard let activation = reader?.activation, activation.link.url == url,
        activation.frame.isMainFrame == frame.isMainFrame, activation.frame.request.url == frame.request.url
      else {
        return EpubLinkActivation(url: url, input: nil)
      }
      return activation.link
    }

    func scrollOrigin(for metrics: [String: Any]) -> EpubPositionOrigin {
      guard metrics["type"] as? String == "navigation", let scrollInput,
        metrics["inputID"] as? String == scrollInput.id.uuidString
      else { return .layout }
      return .navigation(scrollInput)
    }

    #if os(macOS)
      /// Deltas follow the DOM: positive scrolls right or down.
      func scrollWheel(_ input: ReaderNavigationAction, deltaX: CGFloat, deltaY: CGFloat) {
        evaluateJavaScript(
          "window.__kmreaderWheelInput?.('\(input.id.uuidString)', \(deltaX), \(deltaY))"
        ) { [weak self] result, _ in
          if result as? Bool == true { self?.scrollInput = input }
        }
      }
    #endif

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
          \(WebPubLinkScript.resolver)
          const send = value => window.webkit.messageHandlers.readerInput.postMessage(value);
          if (window === window.top) {
            let pending;
            window.readerInput = (isPointer, id) => {
              pending = { isPointer, id };
              return id;
            };
            window.claimReaderInput = isPointer => {
              const id = pending?.isPointer === isPointer ? pending.id : null;
              pending = null;
              return id;
            };
            send(null);
          }
          const claim = isPointer => {
            // Same-origin publication frames share one native dispatch.
            let id;
            try { id = window.top.claimReaderInput(isPointer); } catch { return null; }
            send(id ? { down: id } : null);
            return id;
          };
          const scroll = (id, key) => {
            if (!id || window !== window.top) return;
            window.dispatchEvent(new CustomEvent('kmreaderScrollInput', { detail: id + ':' + key }));
            send({ scroll: id });
          };
          let activation, drag;
          window.addEventListener('pointerdown', event => {
            if (!event.isTrusted || !event.isPrimary || event.button !== 0) return;
            activation = claim(true);
            drag = event.pointerType === 'mouse' ? activation : null;
            const root = document.documentElement;
            if (drag && (event.clientX >= root.clientWidth || event.clientY >= root.clientHeight)) {
              scroll(drag, 'mouse');
              drag = null;
            }
          }, true);
          window.addEventListener('pointermove', event => {
            if (!drag || !event.isTrusted || !event.isPrimary || !(event.buttons & 1)) return;
            // Text selection scrolls only when the drag reaches a viewport edge.
            const pastEdge = (movement, position, size) => movement && (position <= 0 || position >= size);
            if (!pastEdge(event.movementY, event.clientY, window.innerHeight)
              && !pastEdge(event.movementX, event.clientX, window.innerWidth)) return;
            scroll(drag, 'mouse');
            drag = null;
          }, true);
          window.addEventListener('pointerup', () => { drag = null; }, true);
          window.addEventListener('pointercancel', () => { drag = activation = null; }, true);
          window.addEventListener('keydown', event => {
            if (!event.isTrusted || event.repeat) return;
            const id = claim(false);
            if (['ArrowUp', 'ArrowDown', 'ArrowLeft', 'ArrowRight', 'PageUp', 'PageDown', 'Home', 'End', ' '].includes(event.key)) {
              scroll(id, event.key);
            }
            activation = event.key === 'Enter' ? id : null;
          }, true);
          window.addEventListener('click', event => {
            const id = activation;
            activation = null;
            if (!event.isTrusted || !id) return;
            const url = publicationLink(event.target);
            if (url !== null) send({ id, url });
          }, true);
        })();
        """
      controller.addUserScript(
        WKUserScript(
          source: source, injectionTime: .atDocumentStart, forMainFrameOnly: false, in: .defaultClient))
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
      guard let body = message.body as? [String: String] else {
        if message.frameInfo.isMainFrame { scrollInput = nil }
        documentInput = nil
        return
      }
      if let id = body["down"] {
        documentInput = pendingInput?.id.uuidString == id ? pendingInput : nil
        pendingInput = nil
        return
      }
      if let id = body["scroll"], message.frameInfo.isMainFrame {
        scrollInput = documentInput?.id.uuidString == id ? documentInput : nil
        return
      }
      guard let href = body["url"], let url = URL(string: href), let id = body["id"],
        let action = documentInput, action.id.uuidString == id
      else { return }
      activation = (EpubLinkActivation(url: url, input: action), message.frameInfo)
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
