#if os(iOS) || os(macOS)
  import Foundation

  enum WebPubPagedJavaScriptBuilder {
    static let fullExtentGuardScript = """
      var needsFullExtent = preferLast || target > 0 || requiresFullExtent;
      var imageWaitMaxAttempts = 600;
      var imagesPending = function() {
        var imgs = document.images;
        if (!imgs) { return false; }
        var pending = false;
        for (var i = 0; i < imgs.length; i++) {
          var img = imgs[i];
          if (img.loading === 'lazy') { img.loading = 'eager'; }
          if (!img.complete) { pending = true; continue; }
          // Broken images never decode; skip them instead of waiting forever.
          if (img.naturalWidth === 0) { continue; }
          // `complete` only means the bytes arrived; force a decode so the
          // reveal does not paint white raster bands for a few frames.
          if (img.decode && !img.__kmDecoded) {
            if (!img.__kmDecodeRequested) {
              img.__kmDecodeRequested = true;
              (function(el) {
                var done = function() { el.__kmDecoded = true; };
                el.decode().then(done, done);
              })(img);
            }
            pending = true;
          }
        }
        return pending;
      };
      """

    static func makePaginationScript(
      targetPageIndex: Int,
      preferLastPage: Bool,
      waitForLoadEvents: Bool,
      paginationLayout: WebPubPaginationLayout,
      generation: Int = 0,
      requiresFullExtent: Bool = false,
      targetProgression: Double? = nil,
      keepsPlace: Bool
    ) -> String {
      """
      (function() {
        var generation = \(generation);
        window.__kmreaderPaginationGeneration = generation;
        var isCurrent = function() { return window.__kmreaderPaginationGeneration === generation; };
        var target = \(targetPageIndex);
        var targetProgression = \(targetProgression.map { String(min(max($0, 0), 1)) } ?? "null");
        var preferLast = \(preferLastPage ? "true" : "false");
        \(paginationRuntimeScript(paginationLayout: paginationLayout))
        var heldPage = function(metrics) {
          return \(keepsPlace ? "placePage(metrics.pageWidth)" : "null");
        };
        var requiresFullExtent = \(requiresFullExtent ? "true" : "heldPage(measurePagination()) > 0");
        var lastReportedPageCount = 0;
        var hasFinalized = false;

        // Offsets past the first page depend on the full content extent; finalizing
        // while images are still in flight measures a short document and lands
        // mid-chapter once they load.
        \(fullExtentGuardScript)

        \(verticalWritingProbeScript(paginationLayout: paginationLayout))

        var finalize = function() {
          if (!isCurrent()) return;
          if (hasFinalized) return;
          hasFinalized = true;

          if (window.__kmRewriteDarkText) { window.__kmRewriteDarkText(); }
          if (window.__kmClassifyImages) { window.__kmClassifyImages(document.body); }

          var metrics = measurePagination();
          var pageWidth = metrics.pageWidth;
          var currentWidth = metrics.currentWidth;
          // Tolerate scrollWidth integer rounding against the fractional pitch.
          var total = Math.max(1, Math.ceil(currentWidth / pageWidth - 0.002));
          var requestedPage = targetProgression === null ? target : Math.floor(total * targetProgression);
          var held = heldPage(metrics);
          if (held !== null) { requestedPage = held; }
          var finalTarget = preferLast ? (total - 1) : Math.max(0, Math.min(total - 1, requestedPage));

          readingPlace.settle();
          scrollToLogicalOffset(pageWidth * finalTarget, false);

          lastReportedPageCount = total;

          setTimeout(function() {
            if (window.webkit && window.webkit.messageHandlers && window.webkit.messageHandlers.readerBridge) {
              window.webkit.messageHandlers.readerBridge.postMessage({
                type: 'ready',
                totalPages: total,
                currentPage: finalTarget,
                generation: generation
              });
            }
          }, 16);
        };

        var fontsSettled = false;
        if (document.fonts && document.fonts.ready) {
          document.fonts.ready.then(function() { fontsSettled = true; });
        } else {
          fontsSettled = true;
        }

        var startLayoutCheck = function() {
          var lastW = measurePagination().currentWidth;
          var stableCount = 0;
          var attempt = 0;

          var check = function() {
            if (!isCurrent()) return;
            if (hasFinalized) return;

            attempt++;
            if (attempt === 1 && reportVerticalWriting({ generation: generation })) { return; }
            var metrics = measurePagination();
            var currentW = metrics.currentWidth;
            var pageWidth = metrics.pageWidth;

            if (currentW === lastW && currentW > 0) {
              stableCount++;
            } else {
              stableCount = 0;
              lastW = currentW;
            }

            var isProbablyReady = (stableCount >= 4) || (fontsSettled && stableCount >= 2);
            if (needsFullExtent && currentW <= pageWidth && attempt < 40) {
              isProbablyReady = false;
            }

            var waitingForImages = needsFullExtent && attempt < imageWaitMaxAttempts && imagesPending();
            if ((isProbablyReady || attempt >= 60) && !waitingForImages) {
              finalize();
            } else {
              window.requestAnimationFrame(check);
            }
          };
          window.requestAnimationFrame(check);
        };

        var globalTimeout = setTimeout(function() {
          if (!isCurrent()) return;
          finalize();
        }, 10000);

        var loadStarted = false;
        var startOnce = function() {
          if (loadStarted) return;
          loadStarted = true;
          clearTimeout(globalTimeout);
          startLayoutCheck();
        };

        if (!\(waitForLoadEvents ? "true" : "false")) {
          startOnce();
          return;
        }

        if (document.readyState === 'complete') {
          startOnce();
        } else {
          if (document.readyState === 'interactive' || document.readyState === 'loading') {
            document.addEventListener('DOMContentLoaded', function() {
              startOnce();
            });
          }
          window.addEventListener('load', function() {
            startOnce();
          });
        }

        // Late-loading images and publisher DOM mutations keep changing the
        // content extent after the first measure, so the watchers stay alive
        // for the chapter's lifetime instead of disconnecting once the size
        // looks stable. Growth preserves the current page index, so it cannot
        // skip unread pages, and a new viewport size the reader's place;
        // following the end is reserved for explicit last-page navigation at
        // pagination-ready time.
        var repaginateTimer = null;
        var repaginate = function() {
          if (!isCurrent() || !hasFinalized) { return; }
          var metrics = measurePagination();
          var pageWidth = metrics.pageWidth;
          var w = metrics.currentWidth;
          if (pageWidth <= 0 || w <= 0) { return; }
          // Tolerate scrollWidth integer rounding against the fractional pitch.
          var total = Math.max(1, Math.ceil(w / pageWidth - 0.002));
          var isResized = readingPlace.isResized();
          if (total === lastReportedPageCount && !isResized) { return; }
          var held = isResized ? placePage(pageWidth) : null;
          var keepIdx = held === null ? Math.floor(currentLogicalOffset() / pageWidth) : held;
          lastReportedPageCount = total;
          var newPage = Math.max(0, Math.min(total - 1, keepIdx));
          readingPlace.settle();
          scrollToLogicalOffset(pageWidth * newPage, false);
          if (window.webkit && window.webkit.messageHandlers && window.webkit.messageHandlers.readerBridge) {
            window.webkit.messageHandlers.readerBridge.postMessage({
              type: 'pageCountUpdate',
              totalPages: total,
              currentPage: newPage,
              generation: generation
            });
          }
          if (window.__kmRewriteDarkText) { window.__kmRewriteDarkText(); }
          if (window.__kmClassifyImages) { window.__kmClassifyImages(document.body); }
        };
        var scheduleRepaginate = function() {
          if (repaginateTimer) { clearTimeout(repaginateTimer); }
          repaginateTimer = setTimeout(repaginate, 250);
        };

        if (window.ResizeObserver) {
          var ro = new ResizeObserver(function() {
            if (!isCurrent()) {
              ro.disconnect();
              return;
            }
            scheduleRepaginate();
          });
          ro.observe(document.documentElement);
          if (document.body) { ro.observe(document.body); }
        }

        if (window.MutationObserver) {
          var mo = new MutationObserver(function(mutations) {
            if (!isCurrent()) {
              mo.disconnect();
              return;
            }
            for (var i = 0; i < mutations.length; i++) {
              var t = mutations[i].target;
              if (document.body && t && (t === document.body || document.body.contains(t))) {
                scheduleRepaginate();
                return;
              }
            }
          });
          mo.observe(document.documentElement, { childList: true, subtree: true });
        }

        // Native swipes scroll the document without a script of ours.
        readingPlace.onScroll(function() {
          if (reverseScrollLeft) { return; }
          var pageWidth = measurePagination().pageWidth;
          holdPlace(Math.round(currentLogicalOffset() / pageWidth), pageWidth);
        });

        // A pinned body height means late images never trigger the observers
        // above; capture-phase load events still reach us. Match `localName`
        // (XHTML reports lowercase `img`) and recapture the settled page at once
        // so a resize right after restores what is on screen, not a stale anchor.
        document.addEventListener('load', function(event) {
          var t = event.target;
          if (t && (t.localName || '').toLowerCase() === 'img') {
            if (isCurrent() && hasFinalized) {
              var loadedMetrics = measurePagination();
              holdPlace(Math.round(currentLogicalOffset() / loadedMetrics.pageWidth), loadedMetrics.pageWidth);
            }
            scheduleRepaginate();
          }
        }, true);
      })();
      """
    }

    /// Resolves the preserved reading place against the current paged layout and
    /// scrolls to it, returning the page index or null when no place is held.
    static func makeRestoreReadingPlaceScript(paginationLayout: WebPubPaginationLayout) -> String {
      """
      (function() {
        \(paginationRuntimeScript(paginationLayout: paginationLayout))
        var metrics = measurePagination();
        var page = placePage(metrics.pageWidth);
        if (page !== null) { scrollToLogicalOffset(metrics.pageWidth * page, false); }
        return page;
      })();
      """
    }

    static func makeScrollDocumentScript(targetOffset: Double, duration: Double, token: Int) -> String {
      """
      (function() {
        var token = \(token);
        var isCurrent = function() { return window.__kmreaderScrollGeneration === token; };
        if (!isCurrent()) { return false; }
        window.__kmreaderEndScrollInput?.();
        var top = \(targetOffset);
        var duration = \(duration);
        var root = document.documentElement;
        var body = document.body;
        var scrolling = document.scrollingElement || root || body;
        var getCurrentTop = function() {
          return Math.max(
            0,
            window.scrollY
            || (scrolling && scrolling.scrollTop)
            || (root && root.scrollTop)
            || (body && body.scrollTop)
            || 0
          );
        };
        var setTop = function(value) {
          window.scrollTo(0, value);
          if (scrolling) { scrolling.scrollTop = value; }
          if (root) { root.scrollTop = value; }
          if (body) { body.scrollTop = value; }
        };
        var finish = function() {
          if (window.__kmreaderPostMetrics) {
            window.requestAnimationFrame(function() {
              if (isCurrent()) { window.__kmreaderPostMetrics('scroll'); }
            });
          }
        };
        if (window.__kmreaderScrollAnimationFrame) {
          window.cancelAnimationFrame(window.__kmreaderScrollAnimationFrame);
          window.__kmreaderScrollAnimationFrame = null;
        }
        if (!(duration > 0)) {
          setTop(top);
          finish();
          return true;
        }
        var startTop = getCurrentTop();
        var distance = top - startTop;
        if (Math.abs(distance) < 0.5) {
          setTop(top);
          finish();
          return true;
        }
        var startTime = null;
        var easeOutCubic = function(progress) {
          return 1 - Math.pow(1 - progress, 3);
        };
        var step = function(timestamp) {
          if (!isCurrent()) { return; }
          if (startTime === null) {
            startTime = timestamp;
          }
          var progress = Math.min(1, (timestamp - startTime) / (duration * 1000));
          var eased = easeOutCubic(progress);
          setTop(startTop + (distance * eased));
          if (progress < 1) {
            window.__kmreaderScrollAnimationFrame = window.requestAnimationFrame(step);
            return;
          }
          window.__kmreaderScrollAnimationFrame = null;
          finish();
        };
        window.__kmreaderScrollAnimationFrame = window.requestAnimationFrame(step);
        return true;
      })();
      """
    }

    static func makeScrolledPaginationScript(
      targetPageIndex: Int,
      preferLastPage: Bool,
      token: Int,
      requiresFullExtent: Bool,
      waitForStableLayout: Bool,
      targetProgression: Double? = nil,
      keepsPlace: Bool,
      paginationLayout: WebPubPaginationLayout
    ) -> String {
      let settlingScript: String
      if waitForStableLayout {
        settlingScript = """
          var startLayoutCheck = function() {
            var root = document.documentElement;
            var lastH = root.scrollHeight || document.body.scrollHeight;
            var stableCount = 0;
            var attempt = 0;

            var check = function() {
              if (!isCurrent() || hasFinalized) return;

              attempt++;
              var body = document.body;
              var scrolling = document.scrollingElement || root || body;
              var bodyRectHeight = body ? Math.ceil(body.getBoundingClientRect().height) : 0;
              var rootRectHeight = root ? Math.ceil(root.getBoundingClientRect().height) : 0;
              var currentH = Math.max(
                scrolling ? (scrolling.scrollHeight || 0) : 0,
                root ? (root.scrollHeight || 0) : 0,
                body ? (body.scrollHeight || 0) : 0,
                bodyRectHeight,
                rootRectHeight,
                0
              );
              var pageHeight =
                (window.visualViewport && window.visualViewport.height)
                || window.innerHeight
                || root.clientHeight;
              if (!pageHeight || pageHeight <= 0) { pageHeight = 1; }

              if (currentH === lastH && currentH > 0) {
                stableCount++;
              } else {
                stableCount = 0;
                lastH = currentH;
              }

              var isProbablyReady = (stableCount >= 4);
              if (needsFullExtent && currentH <= pageHeight && attempt < 40) {
                isProbablyReady = false;
              }

              var waitingForImages = needsFullExtent && attempt < imageWaitMaxAttempts && imagesPending();
              if ((isProbablyReady || attempt >= 60) && !waitingForImages) {
                finalize();
              } else {
                window.requestAnimationFrame(check);
              }
            };
            window.requestAnimationFrame(check);
          };

          var globalTimeout = setTimeout(function() {
            finalize();
          }, 10000);

          var loadStarted = false;
          var startOnce = function() {
            if (loadStarted) return;
            loadStarted = true;
            clearTimeout(globalTimeout);
            startLayoutCheck();
          };

          if (document.readyState === 'complete') {
            startOnce();
          } else {
            if (document.readyState === 'interactive' || document.readyState === 'loading') {
              document.addEventListener('DOMContentLoaded', function() {
                setTimeout(startOnce, 500);
              });
            }
            window.addEventListener('load', function() {
              startOnce();
            });
          }
          """
      } else {
        settlingScript = """
          var timeout = setTimeout(finalize, 5000);
          var hasStarted = false;
          var start = function() {
            if (hasStarted) { return; }
            hasStarted = true;
            clearTimeout(timeout);
            var attempt = 0;
            var poll = function() {
              if (!isCurrent() || hasFinalized) return;
              attempt++;
              if (needsFullExtent && attempt < imageWaitMaxAttempts && imagesPending()) {
                window.requestAnimationFrame(poll);
                return;
              }
              finalize();
            };
            window.requestAnimationFrame(function() {
              window.requestAnimationFrame(poll);
            });
          };

          if (document.readyState === 'complete') {
            start();
          } else {
            window.addEventListener('load', start, { once: true });
            document.addEventListener('DOMContentLoaded', start, { once: true });
          }
          """
      }
      return """
        (function() {
          var target = \(targetPageIndex);
          var progression = \(targetProgression.map { String($0) } ?? "null");
          var keepsPlace = \(keepsPlace ? "true" : "false");
          var requiresFullExtent = \(requiresFullExtent || targetProgression != nil ? "true" : "false");
          var preferLast = \(preferLastPage ? "true" : "false");
          var token = \(token);
          \(WebPubPagedJavaScriptBuilder.scrolledPaginationGenerationScript)
          \(verticalWritingProbeScript(paginationLayout: paginationLayout))
          if (reportVerticalWriting({ token: token })) { return; }
          var hasFinalized = false;
          \(WebPubPagedJavaScriptBuilder.scrolledPaginationRuntimeScript)
          \(EpubReadingPlaceJavaScript.scrolledScript)

          // Offsets past the first page depend on the full content extent;
          // finalizing while images are still in flight measures a short
          // document and lands mid-chapter once they load.
          \(WebPubPagedJavaScriptBuilder.fullExtentGuardScript)
          var installMetricsBridge = function() {
            window.__kmreaderCurrentToken = token;
            if (window.__kmreaderPostMetrics) {
              return;
            }
            window.__kmreaderPostMetrics = function(type, inputID) {
              if (window.__kmreaderCurrentToken !== window.__kmreaderScrollGeneration) { return; }
              var root = document.documentElement;
              var body = document.body;
              var scrolling = document.scrollingElement || root || body;
              var viewportHeight =
                (window.visualViewport && window.visualViewport.height)
                || window.innerHeight
                || (root && root.clientHeight)
                || 1;
              if (!viewportHeight || viewportHeight <= 0) { viewportHeight = 1; }

              var bodyRectHeight = body ? Math.ceil(body.getBoundingClientRect().height) : 0;
              var rootRectHeight = root ? Math.ceil(root.getBoundingClientRect().height) : 0;
              var contentHeight = Math.max(
                scrolling ? (scrolling.scrollHeight || 0) : 0,
                root ? (root.scrollHeight || 0) : 0,
                body ? (body.scrollHeight || 0) : 0,
                bodyRectHeight,
                rootRectHeight,
                viewportHeight
              );
              var maxScroll = Math.max(0, contentHeight - viewportHeight);
              var scrollTop = Math.max(
                0,
                Math.min(
                  maxScroll,
                  window.scrollY
                  || (scrolling && scrolling.scrollTop)
                  || (root && root.scrollTop)
                  || (body && body.scrollTop)
                  || 0
                )
              );
              var total = Math.max(1, Math.ceil(contentHeight / viewportHeight));
              var currentPage = scrollPageIndex(scrollTop, total, maxScroll);

              if (window.webkit && window.webkit.messageHandlers && window.webkit.messageHandlers.readerBridge) {
                window.webkit.messageHandlers.readerBridge.postMessage({
                  type: type,
                  inputID: inputID || null,
                  token: window.__kmreaderCurrentToken || 0,
                  totalPages: total,
                  currentPage: currentPage,
                  scrollTop: scrollTop,
                  contentHeight: contentHeight,
                  viewportHeight: viewportHeight
                });
              }
            };

            let input = null;
            const endInput = () => { input = null; };
            window.__kmreaderEndScrollInput = endInput;
            const resize = () => {
              endInput();
              if (window.__kmreaderPlace.settled && readingPlace.isResized()) {
                restoreScrolledPlace();
                // Refreshes the shared viewport and content baselines too.
                readingPlace.settle();
              }
              window.__kmreaderPostMetrics('layout');
            };
            const beginInput = (id, key) => {
              input = { id, key, moved: false, top: window.scrollY, extent: document.scrollingElement?.scrollHeight };
            };
            // WebKit can coalesce native ticks or scroll without a DOM wheel.
            // Expire the measurement, keeping the gesture for its next trusted event.
            const measureWheel = event => {
              const gesture = input;
              const sample = { event };
              gesture.sample = sample;
              const expire = () => { if (gesture.sample === sample) gesture.sample = null; };
              // A cancelable event may defer its default scroll until the next render.
              window.requestAnimationFrame(() => {
                if (event?.cancelable && !event.defaultPrevented) window.requestAnimationFrame(expire);
                else expire();
              });
            };
            window.__kmreaderWheelInput = (id, delta) => {
              const root = document.scrollingElement || document.documentElement;
              const limit = root.scrollHeight - root.clientHeight;
              if (delta > 0 ? window.scrollY <= 0 : window.scrollY >= limit) {
                endInput();
                return;
              }
              beginInput(id, 'wheel');
              measureWheel();
              return true;
            };
            window.addEventListener('wheel', event => {
              if (input?.key === 'wheel' && event.isTrusted && event.deltaY) measureWheel(event);
            }, { capture: true, passive: true });
            window.addEventListener('scroll', event => {
              if (event.target !== document) {
                if (input?.key === 'wheel') endInput();
                return;
              }
              if (input && input.extent !== document.scrollingElement?.scrollHeight) return resize();
              if (!input || input.top === window.scrollY) return window.__kmreaderPostMetrics('scroll');
              input.top = window.scrollY;
              if (input.key === 'wheel') {
                const sample = input.sample;
                input.sample = null;
                if (!sample || sample.event?.defaultPrevented) return window.__kmreaderPostMetrics('scroll');
              }
              input.moved = true;
              window.__kmreaderPostMetrics('navigation', input.id);
            }, { capture: true, passive: true });
            window.addEventListener('scrollend', endInput, { passive: true });
            window.addEventListener('kmreaderScrollInput', function(event) {
              if (typeof event.detail !== 'string') return;
              const [id, key] = event.detail.split(':');
              if (id) { beginInput(id, key); }
            });
            const endDrag = () => { if (input?.key === 'mouse') { endInput(); } };
            window.addEventListener('pointerup', endDrag, { passive: true });
            window.addEventListener('pointercancel', endDrag, { passive: true });
            window.addEventListener('keyup', function(event) {
              if (input?.key === event.key && !input.moved && input.top === window.scrollY) { endInput(); }
            });
            window.addEventListener('focusin', endInput, true);
            window.addEventListener('blur', endInput);
            window.addEventListener('resize', resize);
            if (window.visualViewport) {
              window.visualViewport.addEventListener('resize', resize, { passive: true });
            }
          };

          var finalize = function() {
            if (!isCurrent() || hasFinalized) return;
            hasFinalized = true;
            installMetricsBridge();

            var root = document.documentElement;
            var body = document.body;
            var scrolling = document.scrollingElement || root || body;
            var pageHeight =
              (window.visualViewport && window.visualViewport.height)
              || window.innerHeight
              || root.clientHeight;
            if (!pageHeight || pageHeight <= 0) { pageHeight = 1; }

            var bodyRectHeight = body ? Math.ceil(body.getBoundingClientRect().height) : 0;
            var rootRectHeight = root ? Math.ceil(root.getBoundingClientRect().height) : 0;
            var currentHeight = Math.max(
              scrolling ? (scrolling.scrollHeight || 0) : 0,
              root ? (root.scrollHeight || 0) : 0,
              body ? (body.scrollHeight || 0) : 0,
              bodyRectHeight,
              rootRectHeight,
              pageHeight
            );
            var total = Math.max(1, Math.ceil(currentHeight / pageHeight));
            var maxScroll = Math.max(0, currentHeight - pageHeight);

            var requested = preferLast ? total - 1 : (progression !== null ? Math.floor(total * progression) : target);
            var finalTarget = Math.max(0, Math.min(total - 1, requested));
            var offset = scrollPageOffset(finalTarget, total, maxScroll);

            if (!keepsPlace || !restoreScrolledPlace()) {
              window.scrollTo(0, offset);
              if (document.documentElement) { document.documentElement.scrollTop = offset; }
              if (document.body) { document.body.scrollTop = offset; }
              window.__kmreaderPlace.node = null;
            }
            readingPlace.settle();
            readingPlace.onScroll(holdScrolledPlace);
            holdScrolledPlace();

            // Late images or fonts can grow the document without a scroll or resize.
            // Recapture synchronously on real layout displacement so a resize right
            // after never restores a stale anchor.
            var rebaseIfGrown = function() {
              if (isCurrent() && readingPlace.hasContentGrowth()) { rebaseScrolledPlace(); }
            };
            document.addEventListener('load', function(event) {
              var target = event.target;
              // XHTML reports lowercase `img`, matching the paged listener above.
              if (target && (target.localName || '').toLowerCase() === 'img') { rebaseIfGrown(); }
            }, true);
            if (window.ResizeObserver && document.body) {
              var growthObserver = new ResizeObserver(function() {
                if (!isCurrent()) {
                  growthObserver.disconnect();
                  return;
                }
                rebaseIfGrown();
              });
              growthObserver.observe(document.body);
            }

            setTimeout(function() {
              if (isCurrent() && window.__kmreaderPostMetrics) {
                window.__kmreaderPostMetrics('ready');
              }
            }, 60);
          };
          \(settlingScript)
        })();
        """
    }

    static let scrolledPaginationGenerationScript = """
      window.__kmreaderEndScrollInput?.();
      window.__kmreaderScrollGeneration = token;
      if (window.__kmreaderScrollAnimationFrame) {
        window.cancelAnimationFrame(window.__kmreaderScrollAnimationFrame);
        window.__kmreaderScrollAnimationFrame = null;
      }
      var isCurrent = function() { return window.__kmreaderScrollGeneration === token; };
      """

    // Mirrors EpubScrollPagination so native and document offsets round-trip.
    static let scrolledPaginationRuntimeScript = """
      var scrollPageOffset = function(index, total, maxScroll) {
        if (total <= 1) { return 0; }
        return maxScroll * Math.max(0, Math.min(total - 1, index)) / (total - 1);
      };
      var scrollPageIndex = function(offset, total, maxScroll) {
        if (maxScroll <= 0) { return 0; }
        return Math.round(Math.max(0, Math.min(1, offset / maxScroll)) * (total - 1));
      };
      """

    // Scrolls to an in-chapter anchor (footnote, endnote, cross-reference)
    // and lands on the page containing it. Returns the resolved page index,
    // or null when the anchor does not exist so the caller can fall back to the
    // chapter start.
    static func makeScrollToAnchorScript(
      anchor: EpubContentAnchor,
      paginationLayout: WebPubPaginationLayout
    ) -> String {
      return """
        (function() {
          \(paginationRuntimeScript(paginationLayout: paginationLayout))
          \(EpubSearchJavaScript.resolve(anchor))
          if (!el) { return null; }
          var metrics = measurePagination();
          var pageWidth = metrics.pageWidth;
          if (pageWidth <= 0) { return null; }
          var fragments = el.getClientRects();
          var rect = fragments.length ? fragments[0] : el.getBoundingClientRect();
          var page = Math.max(0, Math.floor(logicalStart(rect, pageWidth) / pageWidth));
          var maxPage = Math.max(0, Math.round(metrics.maxScroll / pageWidth));
          if (page > maxPage) { page = maxPage; }
          scrollToLogicalOffset(pageWidth * page, false);
          return page;
        })();
        """
    }

    /// Anchor landing for the continuous-scroll engine: the document scrolls
    /// vertically, so the element is simply scrolled into view.
    static func makeScrollToDocumentAnchorScript(anchor: EpubContentAnchor) -> String {
      return """
        (function() {
          \(EpubSearchJavaScript.resolve(anchor))
          if (!el) { return false; }
          var rects = el.getClientRects();
          var rect = rects.length ? rects[0] : el.getBoundingClientRect();
          window.__kmreaderEndScrollInput?.();
          window.scrollTo({ top: rect.top + window.scrollY, behavior: 'instant' });
          return true;
        })();
        """
    }

    static func makeScrollToPageScript(
      pageIndex: Int,
      animated: Bool,
      paginationLayout: WebPubPaginationLayout
    ) -> String {
      makeScrollToLogicalOffsetScript(
        logicalOffset: "pageWidth * \(pageIndex)",
        animated: animated,
        paginationLayout: paginationLayout
      )
    }

    // Function body for callAsyncJavaScript: resolves after two animation frames,
    // i.e. once the target page has actually painted.
    static func makeScrollToPageAndSettleScript(
      pageIndex: Int,
      paginationLayout: WebPubPaginationLayout
    ) -> String {
      """
      \(paginationRuntimeScript(paginationLayout: paginationLayout))
      var pageWidth = measurePagination().pageWidth;
      scrollToLogicalOffset(pageWidth * \(pageIndex), false);
      await new Promise(function(resolve) {
        requestAnimationFrame(function() { requestAnimationFrame(resolve); });
      });
      var metrics = measurePagination();
      var total = Math.max(1, Math.ceil(metrics.currentWidth / metrics.pageWidth - 0.002));
      return {
        totalPages: total,
        currentPage: Math.max(0, Math.min(total - 1, Math.round(currentLogicalOffset() / metrics.pageWidth)))
      };
      """
    }

    static func makeScrollToLogicalOffsetScript(
      logicalOffset: Double,
      animated: Bool,
      paginationLayout: WebPubPaginationLayout
    ) -> String {
      makeScrollToLogicalOffsetScript(
        logicalOffset: String(
          format: "%.4f",
          locale: Locale(identifier: "en_US_POSIX"),
          logicalOffset
        ),
        animated: animated,
        paginationLayout: paginationLayout
      )
    }

    private static func makeScrollToLogicalOffsetScript(
      logicalOffset: String,
      animated: Bool,
      paginationLayout: WebPubPaginationLayout
    ) -> String {
      """
      (function() {
        \(paginationRuntimeScript(paginationLayout: paginationLayout))
        var pageWidth = measurePagination().pageWidth;
        scrollToLogicalOffset(\(logicalOffset), \(animated ? "true" : "false"));
        return true;
      })();
      """
    }

    // The metadata can miss vertical text: a manifest may not declare it, and
    // Komga reports the series language instead of the book's. Probe the
    // computed style like foliate does and let the native side lay the
    // document out again with the vertical variant. Shared by paged and
    // scrolled layouts; it only ever escalates to vertical.
    private static func verticalWritingProbeScript(paginationLayout: WebPubPaginationLayout) -> String {
      """
      var reportVerticalWriting = function(identity) {
        if (\(paginationLayout == .vertical ? "true" : "false")) { return false; }
        var body = document.body;
        if (!window.getComputedStyle || !body) { return false; }
        var isVertical = [body, body.firstElementChild].some(function(element) {
          return element && (window.getComputedStyle(element).writingMode || '').indexOf('vertical') === 0;
        });
        if (!isVertical) { return false; }
        if (window.webkit && window.webkit.messageHandlers && window.webkit.messageHandlers.readerBridge) {
          window.webkit.messageHandlers.readerBridge.postMessage(
            Object.assign({ type: 'writingModeMismatch', vertical: true }, identity)
          );
        }
        return true;
      };
      """
    }

    private static func paginationRuntimeScript(paginationLayout: WebPubPaginationLayout) -> String {
      """
      var reverseScrollLeft = \(paginationLayout.usesReverseScrollLeft ? "true" : "false");
      var activeLogicalOffset = 0;
      var paginatedBodyChildren = function() {
        var body = document.body;
        if (!body) { return []; }
        return Array.from(body.children);
      };
      var restorePageElementTransforms = function() {
        paginatedBodyChildren().forEach(function(element) {
          if (!element.hasAttribute('data-kmreader-transform-saved')) { return; }
          var originalTransform = element.getAttribute('data-kmreader-original-transform') || '';
          var originalTransition = element.getAttribute('data-kmreader-original-transition') || '';
          if (originalTransform) {
            element.style.transform = originalTransform;
          } else {
            element.style.removeProperty('transform');
          }
          if (originalTransition) {
            element.style.transition = originalTransition;
          } else {
            element.style.removeProperty('transition');
          }
          element.removeAttribute('data-kmreader-transform-saved');
          element.removeAttribute('data-kmreader-original-transform');
          element.removeAttribute('data-kmreader-original-transition');
          element.removeAttribute('data-kmreader-author-transform');
        });
      };
      var applyPageElementTransforms = function(offset, animated) {
        var body = document.body;
        if (!body) { return; }
        if (offset <= 0) {
          activeLogicalOffset = 0;
          restorePageElementTransforms();
          body.classList.remove('kmreader-transform-pagination');
          body.removeAttribute('data-kmreader-logical-offset');
          return;
        }
        activeLogicalOffset = offset;
        body.classList.add('kmreader-transform-pagination');
        body.setAttribute('data-kmreader-logical-offset', String(offset));
        paginatedBodyChildren().forEach(function(element) {
          if (!element.hasAttribute('data-kmreader-transform-saved')) {
            element.setAttribute('data-kmreader-transform-saved', 'true');
            element.setAttribute('data-kmreader-original-transform', element.style.transform || '');
            element.setAttribute('data-kmreader-original-transition', element.style.transition || '');
            var computedTransform = window.getComputedStyle ? window.getComputedStyle(element).transform : '';
            if (!computedTransform || computedTransform === 'none') {
              computedTransform = '';
            }
            element.setAttribute('data-kmreader-author-transform', computedTransform);
          }
          var authorTransform = element.getAttribute('data-kmreader-author-transform') || '';
          var paginationTransform = 'translate3d(' + offset + 'px, 0, 0)';
          element.style.transition = animated ? 'transform 250ms ease' : 'none';
          element.style.transform = authorTransform
            ? (paginationTransform + ' ' + authorTransform)
            : paginationTransform;
        });
      };
      var currentLogicalOffset = function() {
        if (reverseScrollLeft) {
          // Native page turns run standalone scripts that only persist the
          // offset on <body>; the closure variable is stale afterwards.
          var body = document.body;
          if (body && body.hasAttribute('data-kmreader-logical-offset')) {
            var stored = parseFloat(body.getAttribute('data-kmreader-logical-offset') || '0');
            if (!isNaN(stored)) { return stored; }
          }
          return 0;
        }
        var root = document.documentElement;
        var left = window.pageXOffset || (root ? root.scrollLeft : 0) || 0;
        return Math.abs(left);
      };
      \(EpubReadingPlaceJavaScript.pagedScript)
      var measurePagination = function() {
        var root = document.documentElement;
        var body = document.body;
        var previousOffset = currentLogicalOffset();
        if (reverseScrollLeft) {
          restorePageElementTransforms();
        }
        // CSS column pitch is `100vw`, which resolves to the fractional
        // viewport width; clientWidth/innerWidth are integers and would drift
        // by up to 1px per page on fractional-width layouts.
        var pageWidth = (root && root.getBoundingClientRect ? root.getBoundingClientRect().width : 0)
          || (root && root.clientWidth)
          || window.innerWidth;
        if (!pageWidth || pageWidth <= 0) { pageWidth = 1; }
        var currentWidth = Math.max(
          root ? (root.scrollWidth || 0) : 0,
          body ? (body.scrollWidth || 0) : 0,
          pageWidth
        );
        if (reverseScrollLeft && previousOffset > 0) {
          applyPageElementTransforms(previousOffset, false);
        }
        return {
          pageWidth: pageWidth,
          currentWidth: currentWidth,
          maxScroll: Math.max(0, currentWidth - pageWidth)
        };
      };
      var scrollToLogicalOffset = function(logicalOffset, animated) {
        var metrics = measurePagination();
        var offset = Math.max(0, Math.min(logicalOffset, metrics.maxScroll));
        var root = document.documentElement;
        var body = document.body;
        holdPlace(Math.round(offset / metrics.pageWidth), metrics.pageWidth);
        if (reverseScrollLeft && body) {
          applyPageElementTransforms(offset, animated);
          window.scrollTo(0, 0);
          if (root) {
            root.scrollLeft = 0;
            root.scrollTop = 0;
          }
          body.scrollLeft = 0;
          body.scrollTop = 0;
          return;
        }
        var left = reverseScrollLeft ? -offset : offset;
        if (animated) {
          window.scrollTo({ left: left, top: 0, behavior: 'smooth' });
        } else {
          window.scrollTo(left, 0);
        }
        if (root) {
          root.scrollLeft = left;
          root.scrollTop = 0;
        }
        if (body) {
          body.scrollLeft = left;
          body.scrollTop = 0;
        }
      };
      """
    }

  }
#endif
