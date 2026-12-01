#if os(iOS) || os(macOS)
  import Foundation

  enum EpubSearchJavaScript {
    /// Produces an element or a text Range in `el`; both expose client rectangles.
    static func resolve(_ anchor: EpubContentAnchor) -> String {
      switch anchor {
      case .fragment(let fragment):
        return """
          var id = \(WebPubJavaScriptSupport.escapedJSONString(fragment));
          try { id = decodeURIComponent(id); } catch (e) {}
          var el = document.getElementById(id);
          if (!el) {
            try { el = document.getElementsByName(id)[0]; } catch (e) { el = null; }
          }
          """
      case .text(let location):
        return """
          var quote = \(WebPubJavaScriptSupport.escapedJSONString(location.quote));
          var prefix = \(WebPubJavaScriptSupport.escapedJSONString(location.prefix));
          var suffix = \(WebPubJavaScriptSupport.escapedJSONString(location.suffix));
          var expectedOffset = \(location.offset);
          var text = '', starts = [], ends = [];
          var walker = document.createTreeWalker(document.body, NodeFilter.SHOW_TEXT, {
            acceptNode: function(node) {
              return node.parentElement && node.parentElement.closest('script,style,template,rt,rp,[hidden]')
                ? NodeFilter.FILTER_REJECT : NodeFilter.FILTER_ACCEPT;
            }
          });
          var folds = \(EpubSearchCaseFolding.mappingJSON);
          var raw = '', rawStarts = [], rawEnds = [];
          var node;
          while ((node = walker.nextNode())) {
            raw += node.data;
            for (var i = 0; i < node.data.length; i++) {
              rawStarts.push({node: node, offset: i});
              rawEnds.push({node: node, offset: i + 1});
            }
          }
          var segmenter = new Intl.Segmenter('und', { granularity: 'grapheme' });
          for (var part of segmenter.segment(raw)) {
            var character = part.segment;
            var offset = part.index;
            var end = offset + character.length;
            if (/^\\p{White_Space}+$/u.test(character)) continue;
            var normalized = Array.from(character.normalize('NFD'), function(scalar) {
              return folds[scalar] === undefined ? scalar.toLowerCase() : folds[scalar];
            }).join('').normalize('NFD').replace(/\\u00ad/g, '');
            for (var i = 0; i < normalized.length; i++) {
              text += normalized[i];
              starts.push(rawStarts[offset]);
              ends.push(rawEnds[end - 1]);
            }
          }
          var best = -1, bestScore = -1, bestDistance = Infinity;
          if (quote.length) {
            for (var at = text.indexOf(quote); at !== -1; at = text.indexOf(quote, at + 1)) {
              var score = 0;
              for (var i = 0; i < Math.min(prefix.length, at); i++) {
                if (text[at - i - 1] !== prefix[prefix.length - i - 1]) break;
                score++;
              }
              for (var i = 0; i < Math.min(suffix.length, text.length - at - quote.length); i++) {
                if (text[at + quote.length + i] !== suffix[i]) break;
                score++;
              }
              var distance = Math.abs(at - expectedOffset);
              if (score > bestScore || (score === bestScore && distance < bestDistance)) {
                best = at; bestScore = score; bestDistance = distance;
              }
            }
          }
          var el = null;
          if (best >= 0) {
            el = document.createRange();
            el.setStart(starts[best].node, starts[best].offset);
            el.setEnd(ends[best + quote.length - 1].node, ends[best + quote.length - 1].offset);
            if (!el.getClientRects().length) { return null; }
            var selection = window.getSelection();
            if (selection) { selection.removeAllRanges(); selection.addRange(el); }
          }
          """
      }
    }
  }

#endif
