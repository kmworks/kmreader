#if os(iOS) || os(macOS)
  enum WebPubLinkScript {
    static let resolver = """
      const publicationLink = element => {
        const link = element?.closest?.('a, area');
        if (!link) return null;
        const href = link.getAttribute('href')
          ?? link.getAttributeNS('http://www.w3.org/1999/xlink', 'href')
          ?? link.getAttribute('xlink:href');
        return href === null ? null : new URL(href, link.baseURI).href;
      };
      """

    static let hitTest = """
      \(resolver)
      const viewport = window.visualViewport;
      let clientX = viewport ? viewport.offsetLeft + x * viewport.width / width : x;
      let clientY = viewport ? viewport.offsetTop + y * viewport.height / height : y;
      let doc = document;
      while (true) {
        const element = doc.elementFromPoint(clientX, clientY);
        if (!element?.matches('iframe, frame')) return publicationLink(element) !== null;

        // A frame owns its border and any content the reader cannot inspect.
        const child = element.contentDocument;
        const bounds = element.getBoundingClientRect();
        if (!child || !bounds.width || !bounds.height) return true;
        clientX = (clientX - bounds.left) * element.offsetWidth / bounds.width - element.clientLeft;
        clientY = (clientY - bounds.top) * element.offsetHeight / bounds.height - element.clientTop;
        if (clientX < 0 || clientY < 0 || clientX >= element.clientWidth || clientY >= element.clientHeight) {
          return true;
        }
        doc = child;
      }
      """
  }
#endif
