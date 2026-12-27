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
  }
#endif
