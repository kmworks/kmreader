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
      // Map the displayed content box to the child viewport at each level.
      const framePoint = (frame, x, y) => {
        const child = frame.contentWindow;
        const bounds = frame.getBoundingClientRect();
        if (!child || !frame.contentDocument || !bounds.width || !bounds.height) return null;
        const style = frame.ownerDocument.defaultView.getComputedStyle(frame);
        const left = parseFloat(style.paddingLeft);
        const top = parseFloat(style.paddingTop);
        const width = frame.clientWidth - left - parseFloat(style.paddingRight);
        const height = frame.clientHeight - top - parseFloat(style.paddingBottom);
        const localX = (x - bounds.left) * frame.offsetWidth / bounds.width - frame.clientLeft - left;
        const localY = (y - bounds.top) * frame.offsetHeight / bounds.height - frame.clientTop - top;
        if (!(localX >= 0 && localX < width && localY >= 0 && localY < height)) return null;
        return [localX * child.innerWidth / width, localY * child.innerHeight / height];
      };
      const viewport = window.visualViewport;
      let clientX = viewport ? viewport.offsetLeft + x * viewport.width / width : x;
      let clientY = viewport ? viewport.offsetTop + y * viewport.height / height : y;
      let doc = document;
      while (true) {
        const element = doc.elementFromPoint(clientX, clientY);
        if (!element?.matches('iframe, frame')) return publicationLink(element) !== null;
        const point = framePoint(element, clientX, clientY);
        if (!point) return true;
        [clientX, clientY] = point;
        doc = element.contentDocument;
      }
      """
  }
#endif
