#if os(iOS) || os(macOS)
  /// Keeps the reader's place in a chapter as the first character or image on
  /// screen, so a relayout can find it again on whichever page it moved to.
  enum EpubReadingPlaceJavaScript {
    /// Marks the layout as changing. Scroll offsets WebKit adjusts until the next
    /// pagination settles do not come from the reader and must not move the place.
    static let suspendScript = """
      if (window.__kmreaderPlace) { window.__kmreaderPlace.settled = false; }
      """

    static let runtimeScript = """
      var readingPlace = (function() {
        var place = window.__kmreaderPlace;
        if (!place) {
          place = window.__kmreaderPlace = { node: null, offset: 0, settled: false, width: 0, height: 0 };
        }
        var isMedia = function(node) { return /^(img|svg|video|canvas)$/i.test(node.localName || ''); };
        var rectsOf = function(node, start, end) {
          var rects;
          if (node.nodeType === Node.TEXT_NODE) {
            var range = document.createRange();
            range.setStart(node, start);
            range.setEnd(node, end);
            rects = range.getClientRects();
          } else {
            rects = node.getClientRects();
          }
          return Array.from(rects).filter(function(rect) { return rect.width > 0 && rect.height > 0; });
        };
        var rect = function() {
          if (!place.node || !place.node.isConnected) { return null; }
          if (place.node.nodeType === Node.TEXT_NODE && place.offset >= place.node.length) { return null; }
          return rectsOf(place.node, place.offset, place.offset + 1)[0] || null;
        };
        var isResized = function() {
          var root = document.documentElement;
          return place.width !== root.clientWidth || place.height !== root.clientHeight;
        };
        // First character or image that does not lie entirely before the view.
        var find = function(isBefore) {
          var walker = document.createTreeWalker(document.body, NodeFilter.SHOW_ELEMENT | NodeFilter.SHOW_TEXT, {
            acceptNode: function(node) {
              if (node.nodeType === Node.TEXT_NODE || isMedia(node)) { return NodeFilter.FILTER_ACCEPT; }
              var box = node.getBoundingClientRect();
              return box.width > 0 && box.height > 0 && isBefore(box)
                ? NodeFilter.FILTER_REJECT : NodeFilter.FILTER_SKIP;
            }
          });
          var node;
          while ((node = walker.nextNode())) {
            var isText = node.nodeType === Node.TEXT_NODE;
            if (isText && !/\\S/.test(node.data)) { continue; }
            var rects = rectsOf(node, 0, isText ? node.length : 0);
            // An image still loading may turn out to be what the view starts with.
            if (!rects.length && node.complete === false) { return null; }
            if (!rects.length || isBefore(rects[rects.length - 1])) { continue; }
            if (!isText) { return { node: node, offset: 0 }; }
            var low = 0;
            var high = node.length - 1;
            while (low < high) {
              var middle = (low + high) >> 1;
              var next = middle;
              var character = null;
              // Collapsed white space has no box of its own.
              while (next <= high && !(character = rectsOf(node, next, next + 1)[0])) { next++; }
              if (character && isBefore(character)) { low = next + 1; } else { high = middle; }
            }
            while (low < node.length - 1 && !rectsOf(node, low, low + 1).length) { low++; }
            return { node: node, offset: low };
          }
          return null;
        };
        return {
          rect: rect,
          isResized: isResized,
          isSettled: function() { return place.settled && !isResized(); },
          settle: function() {
            place.settled = true;
            place.width = document.documentElement.clientWidth;
            place.height = document.documentElement.clientHeight;
          },
          // The place stays put while it is still in view, so repeated relayouts do not creep.
          hold: function(isBefore, isInView) {
            var current = rect();
            if (current && isInView(current)) { return; }
            var found = find(isBefore);
            place.node = found ? found.node : null;
            place.offset = found ? found.offset : 0;
            current = rect();
            if (!current || !isInView(current)) { place.node = null; }
          },
          // One listener per document; a new pagination replaces the previous one's.
          onScroll: function(handler) {
            if (place.scrollHandler) { window.removeEventListener('scroll', place.scrollHandler); }
            place.scrollHandler = handler;
            window.addEventListener('scroll', handler, { passive: true });
          }
        };
      })();
      """

    /// Holds and finds the place in columns. Needs the pagination runtime.
    static let pagedScript = """
      \(runtimeScript)
      var logicalStart = function(rect, pageWidth) {
        // Later columns lie left of the right-hand origin (negative
        // physical x once the transform shift is removed), so the logical
        // distance is measured back from the active offset. WebKit scrolls
        // these documents sideways when their width changes.
        return reverseScrollLeft
          ? pageWidth + currentLogicalOffset() - rect.right - window.pageXOffset
          : rect.left + currentLogicalOffset();
      };
      var pageOf = function(rect, pageWidth) {
        // Glyphs may overhang the column edge, so go by the middle.
        return Math.floor((logicalStart(rect, pageWidth) + Math.min(rect.width, pageWidth) / 2) / pageWidth);
      };
      var placePage = function(pageWidth) {
        var rect = readingPlace.rect();
        return rect ? Math.max(0, pageOf(rect, pageWidth)) : null;
      };
      var holdPlace = function(page, pageWidth) {
        if (!readingPlace.isSettled()) { return; }
        readingPlace.hold(
          function(rect) { return Math.floor((logicalStart(rect, pageWidth) + rect.width - 1) / pageWidth) < page; },
          function(rect) { return pageOf(rect, pageWidth) === page; }
        );
      };
      """

    /// Holds and restores the place in a continuously scrolled document.
    static let scrolledScript = """
      \(runtimeScript)
      var holdScrolledPlace = function() {
        if (!readingPlace.isSettled()) { return; }
        var place = window.__kmreaderPlace;
        // At its landing the place holds even where the document end kept it from the top.
        if (place.node && Math.abs(window.scrollY - place.landing) <= 1) { return; }
        place.node = null;
        readingPlace.hold(function(rect) { return rect.bottom <= 1; }, function() { return true; });
        var rect = readingPlace.rect();
        if (!rect) { return; }
        // Part of the line or image above the top edge, else its distance from it.
        place.hidden = rect.top < 0 ? -rect.top / rect.height : 0;
        place.inset = Math.max(0, rect.top);
        place.landing = window.scrollY;
      };
      var restoreScrolledPlace = function() {
        var rect = readingPlace.rect();
        if (!rect) { return false; }
        var place = window.__kmreaderPlace;
        window.scrollTo(0, window.scrollY + rect.top + place.hidden * rect.height - place.inset);
        place.landing = window.scrollY;
        return true;
      };
      """
  }
#endif
