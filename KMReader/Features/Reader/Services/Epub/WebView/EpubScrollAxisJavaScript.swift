#if os(iOS) || os(macOS)
  /// The axis a continuously scrolled document reads along: down the page for
  /// horizontal writing, from the right edge leftwards for vertical writing.
  /// Offsets count from the start of the chapter on both, so callers and the
  /// native side never handle physical coordinates.
  enum EpubScrollAxisJavaScript {
    static let runtimeScript = """
      var scrollAxis = function() {
        var root = document.documentElement;
        var body = document.body;
        var scrolling = document.scrollingElement || root || body;
        var writingMode = window.getComputedStyle(body || root).writingMode || '';
        var sideways = writingMode.indexOf('vertical') === 0;
        // WebKit scrolls vertical-rl documents from 0 at the right edge into negative x.
        var sign = sideways ? -1 : 1;
        var size = sideways ? 'width' : 'height';
        var scrollSize = sideways ? 'scrollWidth' : 'scrollHeight';
        var scrollStart = sideways ? 'scrollLeft' : 'scrollTop';
        var scrollers = [scrolling, root, body].filter(Boolean);
        var axis = {
          sideways: sideways,
          viewport: function() {
            return (window.visualViewport && window.visualViewport[size])
              || (sideways ? window.innerWidth : window.innerHeight)
              || (root && (sideways ? root.clientWidth : root.clientHeight))
              || 1;
          },
          scrollExtent: function() { return scrolling ? scrolling[scrollSize] : 0; },
          extent: function() {
            return Math.max.apply(null, scrollers.map(function(element) {
              return Math.max(element[scrollSize] || 0, Math.ceil(element.getBoundingClientRect()[size]));
            }).concat(axis.viewport()));
          },
          maxOffset: function() { return Math.max(0, axis.extent() - axis.viewport()); },
          offset: function() {
            var physical = sideways ? window.scrollX : window.scrollY;
            scrollers.forEach(function(element) { physical = physical || element[scrollStart]; });
            return sign * (physical || 0);
          },
          scrollTo: function(offset) {
            var physical = sign * offset;
            window.scrollTo({ left: sideways ? physical : 0, top: sideways ? 0 : physical, behavior: 'instant' });
            scrollers.forEach(function(element) { element[scrollStart] = physical; });
          },
          scrollBy: function(distance) {
            var physical = sign * distance;
            window.scrollBy({ left: sideways ? physical : 0, top: sideways ? 0 : physical, behavior: 'instant' });
          },
          // Distance of a box's leading and trailing edges from the reading edge of the view.
          start: function(rect) { return sideways ? window.innerWidth - rect.right : rect.top; },
          end: function(rect) { return sideways ? window.innerWidth - rect.left : rect.bottom; },
          size: function(rect) { return rect[size]; },
          // Positive moves on through the chapter, as in DOM wheel events.
          wheelDelta: function(deltaX, deltaY) { return sideways ? -deltaX : deltaY; }
        };
        return axis;
      };
      """
  }
#endif
