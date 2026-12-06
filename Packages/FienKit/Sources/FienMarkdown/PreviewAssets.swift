import Foundation

/// CSS and JS embedded in the preview page.
enum PreviewAssets {
    static let css = #"""
    :root {
      --fg: #1f2328; --fg-muted: #59636e; --bg: #ffffff; --bg-subtle: #f6f8fa;
      --border: #d1d9e0; --border-muted: #d1d9e0b3; --link: #0969da;
      --code-bg: #818b981f; --pre-bg: #f6f8fa; --quote: #59636e; --quote-border: #d1d9e0;
      --mark-bg: #fff8c5; --kbd-bg: #f6f8fa; --row-alt: #f6f8fa;
      color-scheme: light;
    }
    @media (prefers-color-scheme: dark) {
      :root:not(.light) {
        --fg: #f0f6fc; --fg-muted: #9198a1; --bg: #0d1117; --bg-subtle: #151b23;
        --border: #3d444d; --border-muted: #3d444db3; --link: #4493f8;
        --code-bg: #656c7633; --pre-bg: #151b23; --quote: #9198a1; --quote-border: #3d444d;
        --mark-bg: #bb800926; --kbd-bg: #151b23; --row-alt: #151b23;
        color-scheme: dark;
      }
    }
    :root.dark {
      --fg: #f0f6fc; --fg-muted: #9198a1; --bg: #0d1117; --bg-subtle: #151b23;
      --border: #3d444d; --border-muted: #3d444db3; --link: #4493f8;
      --code-bg: #656c7633; --pre-bg: #151b23; --quote: #9198a1; --quote-border: #3d444d;
      --mark-bg: #bb800926; --kbd-bg: #151b23; --row-alt: #151b23;
      color-scheme: dark;
    }
    * { box-sizing: border-box; }
    html { background: var(--bg); -webkit-text-size-adjust: 100%; }
    body {
      margin: 0; background: var(--bg); color: var(--fg);
      font-family: -apple-system, BlinkMacSystemFont, "SF Pro Text", "Helvetica Neue", Helvetica, Arial, sans-serif;
      font-size: var(--fien-font-size, 15px); line-height: 1.6;
      -webkit-font-smoothing: antialiased; text-rendering: optimizeLegibility;
      font-kerning: normal; hanging-punctuation: first;
    }
    .markdown-body { max-width: 860px; margin: 0 auto; padding: 32px 40px 50vh; word-wrap: break-word; }
    .markdown-body > :first-child { margin-top: 0 !important; }
    .fien-anchor { height: 0; margin: 0; padding: 0; }
    p, blockquote, ul, ol, dl, table, pre, details { margin-top: 0; margin-bottom: 1em; }
    a { color: var(--link); text-decoration: none; }
    a:hover { text-decoration: underline; text-underline-offset: 0.2em; }
    strong, b { font-weight: 600; }
    h1, h2, h3, h4, h5, h6 {
      margin: 1.5em 0 0.6em; font-weight: 600; line-height: 1.25; letter-spacing: -0.01em;
      font-family: -apple-system, BlinkMacSystemFont, "SF Pro Display", "Helvetica Neue", sans-serif;
    }
    h1 { font-size: 2em; padding-bottom: 0.3em; border-bottom: 1px solid var(--border-muted); letter-spacing: -0.02em; }
    h2 { font-size: 1.5em; padding-bottom: 0.3em; border-bottom: 1px solid var(--border-muted); }
    h3 { font-size: 1.25em; }
    h4 { font-size: 1em; }
    h5 { font-size: 0.875em; }
    h6 { font-size: 0.85em; color: var(--fg-muted); }
    hr { height: 0.25em; padding: 0; margin: 1.5em 0; background: var(--border); border: 0; border-radius: 2px; }
    blockquote { margin-left: 0; margin-right: 0; padding: 0 1em; color: var(--quote); border-left: 0.25em solid var(--quote-border); }
    blockquote > :first-child { margin-top: 0; }
    blockquote > :last-child { margin-bottom: 0; }
    ul, ol { padding-left: 2em; }
    ul ul, ul ol, ol ol, ol ul { margin-top: 0; margin-bottom: 0; }
    li + li { margin-top: 0.25em; }
    li > p { margin-top: 1em; }
    li > p:first-child { margin-top: 0; }
    ul.contains-task-list { list-style: none; padding-left: 1.4em; }
    li.task-list-item { position: relative; }
    .task-list-item-checkbox { margin: 0 0.35em 0.2em -1.4em; vertical-align: middle; }
    code, kbd, samp, pre {
      font-family: ui-monospace, "SF Mono", SFMono-Regular, Menlo, Consolas, monospace; font-size: 0.875em;
    }
    code { padding: 0.2em 0.4em; margin: 0; background: var(--code-bg); border-radius: 6px; white-space: break-spaces; }
    pre {
      padding: 1em; overflow: auto; line-height: 1.45; background: var(--pre-bg);
      border-radius: 8px; border: 1px solid var(--border-muted);
    }
    pre code { padding: 0; background: transparent; border-radius: 0; font-size: 1em; white-space: pre; word-break: normal; }
    kbd {
      display: inline-block; padding: 0.15em 0.4em; font-size: 0.8em; line-height: 1; vertical-align: middle;
      background: var(--kbd-bg); border: 1px solid var(--border); border-bottom-width: 2px; border-radius: 6px;
    }
    mark { background: var(--mark-bg); color: inherit; }
    table { display: block; width: max-content; max-width: 100%; overflow: auto; border-spacing: 0; border-collapse: collapse; font-variant-numeric: tabular-nums; }
    th, td { padding: 6px 13px; border: 1px solid var(--border); }
    th { font-weight: 600; background: var(--bg-subtle); }
    tbody tr:nth-child(2n) { background: var(--row-alt); }
    img { max-width: 100%; height: auto; border-style: none; background: transparent; }
    del { color: var(--fg-muted); }
    details summary { cursor: pointer; }
    ::selection { background: color-mix(in srgb, var(--link) 30%, transparent); }
    """#

    static let js = #"""
    (function () {
      "use strict";
      // The script runs in <head>, before #fien-content exists: look it up on use.
      function contentEl() { return document.getElementById("fien-content"); }
      var suppressUntil = 0;

      function blocks() { var c = contentEl(); return c ? c.querySelectorAll("[data-line]") : []; }
      function lineOf(el) { return parseInt(el.getAttribute("data-line"), 10) || 0; }
      function topOf(el) { return el.getBoundingClientRect().top + window.scrollY; }

      // Scrolls so the block with the greatest data-line <= line is at the top, interpolating
      // toward the next block for fractional / in-between lines.
      window.fienScrollToLine = function (line) {
        var els = blocks();
        var best = null, bestLine = -1, next = null, nextLine = Infinity;
        for (var i = 0; i < els.length; i++) {
          var l = lineOf(els[i]);
          if (l <= line && l >= bestLine) { best = els[i]; bestLine = l; }
          else if (l > line && l < nextLine) { next = els[i]; nextLine = l; }
        }
        var y = 0;
        if (best) {
          y = topOf(best);
          if (next && nextLine > bestLine) {
            var frac = Math.min(1, Math.max(0, (line - bestLine) / (nextLine - bestLine)));
            var ny = topOf(next);
            if (ny > y) { y += (ny - y) * frac; }
          }
        }
        suppressUntil = performance.now() + 150;
        window.scrollTo({ top: Math.max(0, y), left: window.scrollX, behavior: "instant" });
      };

      // 0-based source line of the top-most visible block (fractional progress folded in).
      window.fienTopLine = function () {
        var els = blocks();
        if (!els.length) { return 0; }
        var best = null, bestTop = -Infinity, bestLine = -1;
        for (var i = 0; i < els.length; i++) {
          var r = els[i].getBoundingClientRect();
          var li = lineOf(els[i]);
          if (r.height === 0 && r.width === 0 && !els[i].classList.contains("fien-anchor")) { continue; }
          if (r.top <= 2 && (r.top > bestTop + 0.5 || (Math.abs(r.top - bestTop) <= 0.5 && li > bestLine))) {
            best = els[i]; bestTop = r.top; bestLine = li;
          }
        }
        if (!best) { return lineOf(els[0]); }
        var line = bestLine, nextLine = Infinity, next = null;
        for (var j = 0; j < els.length; j++) {
          var l = lineOf(els[j]);
          if (l > line && l < nextLine) { nextLine = l; next = els[j]; }
        }
        if (next) {
          var r0 = best.getBoundingClientRect(), r1 = next.getBoundingClientRect();
          var span = r1.top - r0.top;
          if (span > 0) {
            var frac = Math.min(1, Math.max(0, -r0.top / span));
            line = line + Math.floor((nextLine - line) * frac + 0.01);
          }
        }
        return line;
      };

      var lastPost = 0, pending = false, lastSent = -1;
      function report() {
        pending = false;
        lastPost = performance.now();
        var handler = window.webkit && window.webkit.messageHandlers && window.webkit.messageHandlers.fienScroll;
        if (!handler) { return; }
        var line = window.fienTopLine();
        if (line !== lastSent) { lastSent = line; handler.postMessage(line); }
      }
      window.addEventListener("scroll", function () {
        if (performance.now() < suppressUntil) { return; }
        if (pending) { return; }
        pending = true;
        var wait = Math.max(0, 50 - (performance.now() - lastPost));
        setTimeout(report, wait);
      }, { passive: true });

      // Replaces the rendered body while keeping the scroll position (no flash on live edits).
      window.fienSetBody = function (html) {
        var content = contentEl();
        if (!content) { return; }
        var x = window.scrollX, y = window.scrollY;
        content.innerHTML = html;
        suppressUntil = performance.now() + 150;
        window.scrollTo(x, y);
      };

      window.fienSetDark = function (dark) {
        var root = document.documentElement;
        root.classList.toggle("dark", !!dark);
        root.classList.toggle("light", !dark);
      };

      window.fienSetFontSize = function (px) {
        document.documentElement.style.setProperty("--fien-font-size", px + "px");
      };
    })();
    """#
}
