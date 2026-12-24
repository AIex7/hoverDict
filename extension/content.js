(() => {
  if (window.__jitendexOfflineInjected) return;
  window.__jitendexOfflineInjected = true;

  const api = typeof browser !== "undefined" ? browser : chrome;

  const STYLE_ID = "jdx-offline-style";
  const FURIGANA_TIP_ID = "jdx-offline-furigana";
  const ALT_FURIGANA_TIP_ID = "jdx-offline-furigana-alt";
  const DEF_TIP_ID = "jdx-offline-def";
  const HIGHLIGHT_NAME = "jdx-offline-match";

  const JA_CHAR_RE = /[\p{Script=Han}\p{Script=Hiragana}\p{Script=Katakana}ー々]/u;
  const KANJI_RE = /[\p{Script=Han}\u3400-\u4DBF\u4E00-\u9FFF\uF900-\uFAFF々]/u;
  const SKIP_TAGS = new Set(["SCRIPT", "STYLE", "NOSCRIPT", "INPUT", "TEXTAREA", "SELECT", "OPTION"]);
  const INTERACTIVE_SELECTOR = "a, button, input, textarea, select, [role='button'], [role='link']";

  const lookupCache = new Map();
  let settings = {
    enabled: true,
    accentColor: "#166534",
    furiganaOffsetY: 0,
    definitionOffsetY: 0,
    furiganaFontSize: 14,
    definitionFontSize: 14,
    liquidGlass: true
  };
  let hoverSeq = 0;
  let lastKey = "";
  let lastRangeRect = null;
  let lastWordRects = [];
  let hideTimer = null;
  let isTouchDevice = window.matchMedia && window.matchMedia("(pointer: coarse)").matches;

  function toHiragana(str) {
    return String(str || "").replace(/[\u30A1-\u30F6]/g, (ch) =>
      String.fromCharCode(ch.charCodeAt(0) - 0x60)
    );
  }

  function stripOkuriganaReading(expression, reading) {
    const expr = String(expression || "");
    const read = String(reading || "");
    if (!expr || !read || !KANJI_RE.test(expr)) return "";

    let eStart = 0;
    let rStart = 0;
    let eEnd = expr.length;
    let rEnd = read.length;

    while (
      eStart < eEnd &&
      rStart < rEnd &&
      !KANJI_RE.test(expr[eStart]) &&
      toHiragana(expr[eStart]) === toHiragana(read[rStart])
    ) {
      eStart++;
      rStart++;
    }

    while (
      eEnd > eStart &&
      rEnd > rStart &&
      !KANJI_RE.test(expr[eEnd - 1]) &&
      toHiragana(expr[eEnd - 1]) === toHiragana(read[rEnd - 1])
    ) {
      eEnd--;
      rEnd--;
    }

    return read.slice(rStart, rEnd).trim();
  }

  const ACCENT_BG_MAP = {
    "#991b1b": "#e0b3cf", // red
    "#166534": "#9ad4d1", // green
    "#92400e": "#d6c0aa", // yellow
    "#103077": "#bcd0ff", // blue
    "#6b21a8": "#d6c2ef", // magenta
    "#0f766e": "#a7d7ee"  // cyan
  };

  function applyAccentColor(hex) {
    const raw = String(hex || "").trim().toLowerCase();
    const color = ACCENT_BG_MAP[raw] ? raw : "#166534";
    const bg = ACCENT_BG_MAP[color];
    const r = parseInt(color.slice(1, 3), 16);
    const g = parseInt(color.slice(3, 5), 16);
    const b = parseInt(color.slice(5, 7), 16);
    const root = document.documentElement;
    root.style.setProperty("--jdx-accent", color);
    root.style.setProperty("--jdx-accent-tint", bg);
    root.style.setProperty("--jdx-accent-border", `rgba(${r}, ${g}, ${b}, 0.22)`);
  }

  function applyVisualSettings() {
    applyAccentColor(settings.accentColor);
    const root = document.documentElement;
    const furiSize = Math.max(8, Math.min(28, Number(settings.furiganaFontSize) || 14));
    const defSize = Math.max(8, Math.min(28, Number(settings.definitionFontSize) || 14));
    root.style.setProperty("--jdx-furi-size", `${furiSize}px`);
    root.style.setProperty("--jdx-def-size", `${defSize}px`);

    const isLiquid = settings.liquidGlass !== false;
    if (isLiquid) {
      root.style.setProperty("--jdx-tip-bg", "rgba(255, 255, 255, 0.58)");
      root.style.setProperty("--jdx-tip-filter", "blur(22px) saturate(185%)");
      root.style.setProperty("--jdx-tip-border", "rgba(255, 255, 255, 0.72)");
      root.style.setProperty(
        "--jdx-tip-shadow",
        "0 8px 28px rgba(0, 0, 0, 0.14), inset 0 1px 0 rgba(255, 255, 255, 0.92), inset 0 -1px 0 rgba(255, 255, 255, 0.3)"
      );
    } else {
      root.style.setProperty("--jdx-tip-bg", "rgba(255, 255, 255, 0.94)");
      root.style.setProperty("--jdx-tip-filter", "blur(10px)");
      root.style.setProperty("--jdx-tip-border", "rgba(0, 0, 0, 0.1)");
      root.style.setProperty("--jdx-tip-shadow", "0 4px 14px rgba(0, 0, 0, 0.12)");
    }
  }

  function ensureStyles() {
    if (document.getElementById(STYLE_ID)) return;
    const style = document.createElement("style");
    style.id = STYLE_ID;
    style.textContent = `
      ::highlight(${HIGHLIGHT_NAME}) {
        background-color: var(--jdx-accent-tint, rgba(16, 48, 119, 0.14));
      }
      #${FURIGANA_TIP_ID},
      #${ALT_FURIGANA_TIP_ID} {
        position: fixed;
        z-index: 2147483647;
        padding: 1px 6px;
        border-radius: 6px;
        background: var(--jdx-tip-bg, rgba(255, 255, 255, 0.94));
        color: var(--jdx-accent, #103077);
        border: 1px solid var(--jdx-tip-border, var(--jdx-accent-border, rgba(16, 48, 119, 0.18)));
        box-shadow: var(--jdx-tip-shadow, 0 2px 8px rgba(0, 0, 0, 0.1));
        backdrop-filter: var(--jdx-tip-filter, blur(10px));
        -webkit-backdrop-filter: var(--jdx-tip-filter, blur(10px));
        font-family: -apple-system, BlinkMacSystemFont, "SF Pro Text", sans-serif;
        font-size: var(--jdx-furi-size, 14px);
        font-weight: 600;
        line-height: 1.25;
        white-space: nowrap;
        pointer-events: none;
      }
      #${ALT_FURIGANA_TIP_ID} {
        color: #1d1d1f;
      }
      #${FURIGANA_TIP_ID}.jdx-vertical,
      #${ALT_FURIGANA_TIP_ID}.jdx-vertical {
        writing-mode: vertical-rl;
        padding: 6px 2px;
      }
      #${DEF_TIP_ID} {
        position: fixed;
        z-index: 2147483647;
        max-width: 240px;
        padding: 5px 8px;
        border-radius: 8px;
        background: var(--jdx-tip-bg, rgba(255, 255, 255, 0.94));
        color: #1d1d1f;
        border: 1px solid var(--jdx-tip-border, rgba(0, 0, 0, 0.1));
        box-shadow: var(--jdx-tip-shadow, 0 4px 14px rgba(0, 0, 0, 0.12));
        backdrop-filter: var(--jdx-tip-filter, blur(10px));
        -webkit-backdrop-filter: var(--jdx-tip-filter, blur(10px));
        font-family: -apple-system, BlinkMacSystemFont, "SF Pro Text", sans-serif;
        font-size: var(--jdx-def-size, 14px);
        line-height: 1.3;
        pointer-events: none;
      }
      #${DEF_TIP_ID} .jdx-senses {
        display: flex;
        flex-direction: column;
        gap: 2px;
      }
      #${DEF_TIP_ID} .jdx-sense {
        display: flex;
        gap: 4px;
        color: #2c2c2e;
      }
      #${DEF_TIP_ID} .jdx-num {
        color: #8e8e93;
        font-weight: 600;
        flex-shrink: 0;
      }
    `;
    (document.head || document.documentElement).appendChild(style);
  }

  function ensureTip(id) {
    let el = document.getElementById(id);
    if (el) return el;
    el = document.createElement("div");
    el.id = id;
    el.hidden = true;
    document.documentElement.appendChild(el);
    return el;
  }

  function clearHighlight() {
    if (typeof CSS !== "undefined" && CSS.highlights) {
      CSS.highlights.delete(HIGHLIGHT_NAME);
    }
  }

  function setHighlight(range) {
    if (typeof CSS !== "undefined" && CSS.highlights && typeof Highlight === "function") {
      try {
        // Delete first to avoid WebKit/iOS Safari leaving stale painted highlights
        // when replacing a range without scrolling.
        CSS.highlights.delete(HIGHLIGHT_NAME);
        CSS.highlights.set(HIGHLIGHT_NAME, new Highlight(range));
      } catch {
        // Ignore if unsupported.
      }
    }
  }

  function cancelHide() {
    if (hideTimer) {
      clearTimeout(hideTimer);
      hideTimer = null;
    }
  }

  function hidePopups() {
    cancelHide();
    const furi = document.getElementById(FURIGANA_TIP_ID);
    const altFuri = document.getElementById(ALT_FURIGANA_TIP_ID);
    const def = document.getElementById(DEF_TIP_ID);
    if (furi) furi.hidden = true;
    if (altFuri) altFuri.hidden = true;
    if (def) def.hidden = true;
    clearHighlight();
    lastKey = "";
    lastRangeRect = null;
    lastWordRects = [];
  }

  function scheduleHide() {
    if (hideTimer) return;
    hideTimer = setTimeout(() => {
      hideTimer = null;
      hidePopups();
    }, 80);
  }

  function pointInRects(x, y, rects, pad = 3) {
    for (const r of rects) {
      if (x >= r.left - pad && x <= r.right + pad && y >= r.top - pad && y <= r.bottom + pad) {
        return true;
      }
    }
    return false;
  }

  function positionFurigana(tip, rect, vertical = false) {
    const margin = 6;
    const offsetY = Number(settings.furiganaOffsetY) || 0;
    tip.classList.toggle("jdx-vertical", vertical);
    tip.style.left = "0px";
    tip.style.top = "0px";
    const tipRect = tip.getBoundingClientRect();
    const vw = window.innerWidth || document.documentElement.clientWidth;
    const vh = window.innerHeight || document.documentElement.clientHeight;

    let left;
    let top;
    if (vertical) {
      left = rect.right + 3;
      if (left + tipRect.width > vw - margin) {
        left = Math.max(margin, rect.left - tipRect.width - 3);
      }
      top = rect.top + rect.height / 2 - tipRect.height / 2 + offsetY;
      top = Math.max(margin, Math.min(vh - tipRect.height - margin, top));
    } else {
      left = rect.left + rect.width / 2 - tipRect.width / 2;
      left = Math.max(margin, Math.min(vw - tipRect.width - margin, left));

      top = rect.top - tipRect.height - 2 + offsetY;
      if (top < margin) {
        top = rect.bottom + 2 + offsetY;
      }
    }

    tip.style.left = `${Math.round(left)}px`;
    tip.style.top = `${Math.round(top)}px`;
  }

  function positionAltFurigana(altTip, primaryTip, vertical = false) {
    const margin = 6;
    const gap = 4;
    altTip.classList.toggle("jdx-vertical", vertical);
    altTip.style.left = "0px";
    altTip.style.top = "0px";
    const primaryRect = primaryTip.getBoundingClientRect();
    const altRect = altTip.getBoundingClientRect();
    const vw = window.innerWidth || document.documentElement.clientWidth;
    const vh = window.innerHeight || document.documentElement.clientHeight;

    let left;
    let top;
    if (vertical) {
      left = primaryRect.left;
      top = primaryRect.bottom + gap;
      if (top + altRect.height > vh - margin) {
        top = Math.max(margin, primaryRect.top - altRect.height - gap);
      }
    } else {
      left = primaryRect.right + gap;
      if (left + altRect.width > vw - margin) {
        left = Math.max(margin, primaryRect.left - altRect.width - gap);
      }
      top = primaryRect.top;
    }

    altTip.style.left = `${Math.round(left)}px`;
    altTip.style.top = `${Math.round(top)}px`;
  }

  function isVerticalElement(el) {
    if (!el || typeof window.getComputedStyle !== "function") return false;
    const wm = window.getComputedStyle(el).writingMode || "";
    return wm.startsWith("vertical-") || wm.startsWith("sideways-");
  }

  function positionDef(tip, rect, vertical = false) {
    const margin = 6;
    const gap = vertical ? 8 : 4;
    const offsetY = Number(settings.definitionOffsetY) || 0;
    tip.style.left = "0px";
    tip.style.top = "0px";
    const tipRect = tip.getBoundingClientRect();
    const vw = window.innerWidth || document.documentElement.clientWidth;
    const vh = window.innerHeight || document.documentElement.clientHeight;

    let left;
    let top;
    if (vertical) {
      left = rect.left - tipRect.width - gap;
      if (left < margin) {
        left = Math.min(vw - tipRect.width - margin, rect.right + gap);
      }
      top = rect.top + rect.height / 2 - tipRect.height / 2 + offsetY;
      top = Math.max(margin, Math.min(vh - tipRect.height - margin, top));
    } else {
      left = rect.left + rect.width / 2 - tipRect.width / 2;
      left = Math.max(margin, Math.min(vw - tipRect.width - margin, left));

      top = rect.bottom + gap + offsetY;
      if (top + tipRect.height > vh - margin) {
        top = Math.max(margin, rect.top - tipRect.height - 24 - offsetY);
      }
    }

    tip.style.left = `${Math.round(left)}px`;
    tip.style.top = `${Math.round(top)}px`;
  }

  function getRectNearPoint(range, x, y) {
    const rects = Array.from(range.getClientRects()).filter((r) => r.width > 0 && r.height > 0);
    if (rects.length === 0) return range.getBoundingClientRect();
    if (rects.length === 1) return rects[0];

    let best = rects[0];
    let bestDist = Infinity;
    for (const r of rects) {
      if (x >= r.left && x <= r.right && y >= r.top && y <= r.bottom) {
        return r;
      }
      const dx = x < r.left ? r.left - x : x > r.right ? x - r.right : 0;
      const dy = y < r.top ? r.top - y : y > r.bottom ? y - r.bottom : 0;
      const dist = dx * dx + dy * dy;
      if (dist < bestDist) {
        bestDist = dist;
        best = r;
      }
    }
    return best;
  }

  function renderDef(tip, match) {
    tip.textContent = "";
    const senses = Array.isArray(match.senses) ? match.senses.slice(0, 3) : [];
    if (senses.length === 0) return;

    const list = document.createElement("div");
    list.className = "jdx-senses";
    senses.forEach((glosses, idx) => {
      const row = document.createElement("div");
      row.className = "jdx-sense";
      if (senses.length > 1) {
        const dot = document.createElement("span");
        dot.className = "jdx-num";
        dot.textContent = "•";
        row.appendChild(dot);
      }
      const def = document.createElement("span");
      def.textContent = Array.isArray(glosses) ? glosses.slice(0, 2).join("; ") : String(glosses);
      row.appendChild(def);
      list.appendChild(row);
    });
    tip.appendChild(list);
  }

  const BLOCK_STOP_TAGS = new Set([
    "P", "DIV", "LI", "H1", "H2", "H3", "H4", "H5", "H6",
    "BLOCKQUOTE", "TD", "TH", "DD", "DT", "FIGCAPTION", "ARTICLE", "SECTION", "MAIN", "BODY"
  ]);
  const RUBY_SKIP_TAGS = new Set(["RT", "RP"]);

  function findBlockAncestor(el) {
    let curr = el;
    while (curr && curr !== document.body) {
      if (BLOCK_STOP_TAGS.has(curr.tagName)) return curr;
      curr = curr.parentElement;
    }
    return document.body;
  }

  function shouldSkipTextNode(node) {
    let curr = node.parentElement;
    while (curr && curr !== document.body) {
      if (SKIP_TAGS.has(curr.tagName) || RUBY_SKIP_TAGS.has(curr.tagName) || curr.isContentEditable) {
        return true;
      }
      if (
        curr.id === FURIGANA_TIP_ID ||
        curr.id === ALT_FURIGANA_TIP_ID ||
        curr.id === DEF_TIP_ID ||
        curr.id === "jdx-caption-hint" ||
        curr.classList?.contains("jdx-caption-controls")
      ) {
        return true;
      }
      curr = curr.parentElement;
    }
    return false;
  }

  function buildVirtualContext(targetNode, targetOffset, maxBefore = 8, maxAfter = 12) {
    const block = findBlockAncestor(targetNode.parentElement);
    const walker = document.createTreeWalker(block, NodeFilter.SHOW_TEXT, {
      acceptNode(n) {
        if (!n.nodeValue) return NodeFilter.FILTER_REJECT;
        if (shouldSkipTextNode(n)) return NodeFilter.FILTER_REJECT;
        return NodeFilter.FILTER_ACCEPT;
      }
    });

    const nodes = [];
    let targetIdx = -1;
    let curr;
    while ((curr = walker.nextNode())) {
      if (curr === targetNode) targetIdx = nodes.length;
      nodes.push(curr);
    }
    if (targetIdx === -1) return null;

    // Collect characters BEFORE targetOffset (walking backward across siblings / <ruby>).
    const beforeParts = [];
    let beforeLen = 0;
    {
      const head = targetNode.nodeValue.slice(0, targetOffset);
      if (head.length > 0) {
        const take = Math.min(head.length, maxBefore);
        const start = head.length - take;
        beforeParts.unshift({ node: targetNode, nodeStart: start, text: head.slice(start) });
        beforeLen += take;
      }
      for (let i = targetIdx - 1; i >= 0 && beforeLen < maxBefore; i--) {
        const n = nodes[i];
        const v = n.nodeValue;
        const need = maxBefore - beforeLen;
        const take = Math.min(v.length, need);
        const start = v.length - take;
        beforeParts.unshift({ node: n, nodeStart: start, text: v.slice(start) });
        beforeLen += take;
      }
    }

    // Collect characters FROM targetOffset onward (walking forward across siblings / <ruby>).
    const afterParts = [];
    let afterLen = 0;
    {
      const tail = targetNode.nodeValue.slice(targetOffset);
      if (tail.length > 0) {
        const take = Math.min(tail.length, maxAfter);
        afterParts.push({ node: targetNode, nodeStart: targetOffset, text: tail.slice(0, take) });
        afterLen += take;
      }
      for (let i = targetIdx + 1; i < nodes.length && afterLen < maxAfter; i++) {
        const n = nodes[i];
        const v = n.nodeValue;
        const need = maxAfter - afterLen;
        const take = Math.min(v.length, need);
        afterParts.push({ node: n, nodeStart: 0, text: v.slice(0, take) });
        afterLen += take;
      }
    }

    const parts = [...beforeParts, ...afterParts];
    let slice = "";
    const segments = [];
    for (const p of parts) {
      const sStart = slice.length;
      slice += p.text;
      segments.push({ node: p.node, nodeStart: p.nodeStart, start: sStart, end: slice.length });
    }

    function mapPos(index, isEnd = false) {
      const clamped = Math.max(0, Math.min(slice.length, index));
      if (segments.length === 0) return { node: targetNode, offset: targetOffset };
      for (const seg of segments) {
        if (isEnd ? clamped <= seg.end : clamped < seg.end) {
          return { node: seg.node, offset: seg.nodeStart + (clamped - seg.start) };
        }
      }
      const last = segments[segments.length - 1];
      return { node: last.node, offset: last.nodeStart + (last.end - last.start) };
    }

    return {
      node: targetNode,
      offset: targetOffset,
      cursor: beforeLen,
      slice,
      mapPos
    };
  }

  function getCaretTextAt(x, y) {
    if (typeof document.caretRangeFromPoint !== "function") return null;
    const range = document.caretRangeFromPoint(x, y);
    if (!range) return null;
    const node = range.startContainer;
    if (!node || node.nodeType !== Node.TEXT_NODE) return null;
    if (shouldSkipTextNode(node)) return null;

    const text = node.nodeValue || "";
    const offset = range.startOffset;
    if (offset < 0 || offset >= text.length) return null;

    const ch = text[offset];
    if (!JA_CHAR_RE.test(ch)) return null;

    // Verify pointer is actually over the character rect (avoids firing in empty line margins).
    const charRange = document.createRange();
    charRange.setStart(node, offset);
    charRange.setEnd(node, Math.min(text.length, offset + 1));
    const charRect = charRange.getBoundingClientRect();
    if (
      charRect.width === 0 ||
      x < charRect.left - 8 ||
      x > charRect.right + 8 ||
      y < charRect.top - 8 ||
      y > charRect.bottom + 8
    ) {
      return null;
    }

    return buildVirtualContext(node, offset, 8, 12);
  }

  async function lookupAtPoint(x, y, allowInteractive = false) {
    if (!settings.enabled) return false;

    // Anti-flicker: if hovering and still inside the active word's rect(s), keep it steady.
    if (allowInteractive && lastWordRects.length > 0 && pointInRects(x, y, lastWordRects, 3)) {
      cancelHide();
      return true;
    }

    if (!allowInteractive) {
      const el = document.elementFromPoint(x, y);
      if (el && el.closest(INTERACTIVE_SELECTOR)) {
        hidePopups();
        return false;
      }
      // On touch tap, immediately clear the previous highlight before the async lookup.
      clearHighlight();
    }

    const caret = getCaretTextAt(x, y);
    if (!caret) {
      if (allowInteractive) {
        scheduleHide();
      } else {
        hidePopups();
      }
      return false;
    }

    cancelHide();
    const cacheKey = `${caret.cursor}:${caret.slice}`;
    const key = `${caret.offset}:${cacheKey}`;
    if (key === lastKey && lastRangeRect) return true;

    const seq = ++hoverSeq;
    let match = lookupCache.get(cacheKey);
    if (match === undefined) {
      try {
        const res = await api.runtime.sendMessage({
          type: "LOOKUP_AT",
          text: caret.slice,
          cursor: caret.cursor
        });
        match = res?.ok && res.match ? res.match : null;
        if (lookupCache.size > 2000) lookupCache.clear();
        lookupCache.set(cacheKey, match);
      } catch {
        return false;
      }
    }

    if (seq !== hoverSeq) return false;
    if (!match || !caret.node.isConnected) {
      hidePopups();
      return false;
    }

    const sliceStart = Math.max(0, Math.min(caret.slice.length - 1, Number(match.startOffset) || 0));
    const sliceLen = Math.max(
      1,
      Math.min(match.matchLength || match.expression.length, caret.slice.length - sliceStart)
    );
    const startPos = caret.mapPos(sliceStart, false);
    const endPos = caret.mapPos(sliceStart + sliceLen, true);
    if (!startPos.node.isConnected || !endPos.node.isConnected) {
      hidePopups();
      return false;
    }

    const wordRange = document.createRange();
    wordRange.setStart(startPos.node, startPos.offset);
    wordRange.setEnd(endPos.node, endPos.offset);
    const rect = getRectNearPoint(wordRange, x, y);
    if (rect.width === 0 || rect.height === 0) return false;

    lastKey = key;
    lastRangeRect = rect;
    lastWordRects = Array.from(wordRange.getClientRects()).filter((r) => r.width > 0 && r.height > 0);
    if (lastWordRects.length === 0) lastWordRects = [rect];
    cancelHide();
    ensureStyles();
    setHighlight(wordRange);

    const matchedSurface = caret.slice.slice(sliceStart, sliceStart + sliceLen);
    const furiganaText =
      stripOkuriganaReading(match.expression, match.reading) ||
      stripOkuriganaReading(matchedSurface, match.reading);
    let altFuriganaText = "";
    if (match.altReading) {
      altFuriganaText =
        stripOkuriganaReading(match.expression, match.altReading) ||
        stripOkuriganaReading(matchedSurface, match.altReading);
      if (altFuriganaText === furiganaText) altFuriganaText = "";
    }

    // Anchor the furigana pill directly above the kanji portion (e.g. 番組 inside ラジオ番組).
    let furiRect = rect;
    let kStart = 0;
    let kEnd = matchedSurface.length;
    while (kStart < kEnd && !KANJI_RE.test(matchedSurface[kStart])) kStart++;
    while (kEnd > kStart && !KANJI_RE.test(matchedSurface[kEnd - 1])) kEnd--;
    if (kStart < kEnd && (kStart > 0 || kEnd < matchedSurface.length)) {
      const kStartPos = caret.mapPos(sliceStart + kStart, false);
      const kEndPos = caret.mapPos(sliceStart + kEnd, true);
      if (kStartPos.node.isConnected && kEndPos.node.isConnected) {
        const kanjiRange = document.createRange();
        kanjiRange.setStart(kStartPos.node, kStartPos.offset);
        kanjiRange.setEnd(kEndPos.node, kEndPos.offset);
        const kr = getRectNearPoint(kanjiRange, x, y);
        if (kr.width > 0 && kr.height > 0) {
          furiRect = kr;
        }
      }
    }

    const vertical = isVerticalElement(startPos.node.parentElement || caret.node.parentElement);

    const furiTip = ensureTip(FURIGANA_TIP_ID);
    const altFuriTip = ensureTip(ALT_FURIGANA_TIP_ID);
    if (furiganaText) {
      furiTip.textContent = furiganaText;
      furiTip.hidden = false;
      positionFurigana(furiTip, furiRect, vertical);
      if (altFuriganaText) {
        altFuriTip.textContent = altFuriganaText;
        altFuriTip.hidden = false;
        positionAltFurigana(altFuriTip, furiTip, vertical);
      } else {
        altFuriTip.hidden = true;
      }
    } else {
      furiTip.hidden = true;
      altFuriTip.hidden = true;
    }

    const defTip = ensureTip(DEF_TIP_ID);
    if (Array.isArray(match.senses) && match.senses.length > 0) {
      renderDef(defTip, match);
      defTip.hidden = false;
      positionDef(defTip, rect, vertical);
    } else {
      defTip.hidden = true;
    }

    return true;
  }

  async function loadSettings() {
    try {
      const res = await api.runtime.sendMessage({ type: "GET_SETTINGS" });
      if (res?.ok && res.settings) {
        settings = { ...settings, ...res.settings };
        applyVisualSettings();
      }
    } catch {
      // Ignore.
    }
  }

  // Keep settings synced live when changed in popup.
  if (api.storage?.onChanged) {
    api.storage.onChanged.addListener((changes, area) => {
      if (area !== "local") return;
      for (const [key, change] of Object.entries(changes)) {
        settings[key] = change.newValue;
      }
      applyVisualSettings();
      if (settings.enabled === false) hidePopups();
    });
  }

  // macOS: hover lookup (skip links/buttons? No, on mouse hover it won't block clicking links!).
  if (!isTouchDevice) {
    let moveRaf = null;
    document.addEventListener(
      "pointermove",
      (event) => {
        if (event.pointerType === "touch") return;
        const { clientX, clientY } = event;
        if (moveRaf) cancelAnimationFrame(moveRaf);
        moveRaf = requestAnimationFrame(() => {
          lookupAtPoint(clientX, clientY, true);
        });
      },
      { passive: true }
    );
  }

  // iOS (and touch): single tap lookup on non-interactive Japanese text (skips links/buttons).
  document.addEventListener(
    "click",
    (event) => {
      if (!isTouchDevice && event.pointerType !== "touch") return;
      const target = event.target instanceof Element ? event.target : null;
      if (target && target.closest(INTERACTIVE_SELECTOR)) {
        hidePopups();
        return;
      }
      lookupAtPoint(event.clientX, event.clientY, false);
    },
    { passive: true }
  );

  window.addEventListener("scroll", hidePopups, { passive: true });
  loadSettings();

  // Live Caption Droplet (top frame, desktop/macOS)
  if (!isTouchDevice && window.top === window) {
    const DROPLET_ID = "jdx-caption-droplet";
    const DROPLET_STYLE_ID = "jdx-caption-droplet-style";
    const HINT_ID = "jdx-caption-hint";
    let pollTimer = null;
    let placementActive = false;

    function ensureDropletStyles() {
      if (document.getElementById(DROPLET_STYLE_ID)) return;
      const style = document.createElement("style");
      style.id = DROPLET_STYLE_ID;
      style.textContent = `
        #${HINT_ID} {
          position: fixed;
          top: 16px;
          left: 50%;
          transform: translateX(-50%);
          z-index: 2147483647;
          padding: 7px 14px;
          border-radius: 999px;
          background: rgba(255, 255, 255, 0.96);
          color: #1d1d1f;
          border: 1px solid rgba(0, 0, 0, 0.14);
          box-shadow: 0 6px 22px rgba(0, 0, 0, 0.18);
          font-family: -apple-system, BlinkMacSystemFont, "SF Pro Text", sans-serif;
          font-size: 13px;
          font-weight: 600;
          pointer-events: none;
        }
        #${DROPLET_ID} {
          position: absolute !important;
          z-index: 2147483646 !important;
          min-width: 220px;
          max-width: min(88vw, 760px);
          padding: 10px 16px;
          border-radius: 12px;
          background: rgba(255, 255, 255, 0.96);
          color: #1d1d1f;
          border: 1px solid rgba(0, 0, 0, 0.12);
          box-shadow: 0 8px 28px rgba(0, 0, 0, 0.16);
          backdrop-filter: blur(18px) saturate(160%);
          -webkit-backdrop-filter: blur(18px) saturate(160%);
          font-family: -apple-system, BlinkMacSystemFont, "SF Pro Text", sans-serif;
          font-size: 22px;
          font-weight: 500;
          line-height: 1.4;
          color-scheme: light;
          transform: none !important;
        }
        #${DROPLET_ID} .jdx-caption-text {
          color: #1d1d1f;
          user-select: text;
          -webkit-user-select: text;
          white-space: pre-wrap;
          word-break: break-word;
          min-height: 1.3em;
          margin: 0;
        }
      `;
      (document.head || document.documentElement).appendChild(style);
    }

    function stopDropletPolling() {
      if (pollTimer) {
        clearInterval(pollTimer);
        pollTimer = null;
      }
      api.runtime.sendMessage({ type: "CAPTION_STOP" }).catch(() => {});
    }

    function removeDroplet() {
      stopDropletPolling();
      const existing = document.getElementById(DROPLET_ID);
      if (existing) existing.remove();
    }

    function placeDropletAt(x, y) {
      ensureDropletStyles();
      removeDroplet();

      const box = document.createElement("div");
      box.id = DROPLET_ID;
      box.title = "Hold Option (⌥) and drag to move";

      const textEl = document.createElement("div");
      textEl.className = "jdx-caption-text";
      textEl.textContent = "Listening…";

      box.appendChild(textEl);
      document.documentElement.appendChild(box);

      const vw = window.innerWidth || document.documentElement.clientWidth;
      const r = box.getBoundingClientRect();
      const pageX = x + window.scrollX;
      const pageY = y + window.scrollY;
      const maxLeft = window.scrollX + vw - r.width - 10;
      box.style.left = `${Math.max(10, Math.min(maxLeft, pageX - r.width / 2))}px`;
      box.style.top = `${Math.max(10, pageY - r.height / 2)}px`;

      // Hold Option (⌥) and drag anywhere on the droplet to reposition without breaking text selection.
      let dragging = false;
      let startX = 0;
      let startY = 0;
      let origLeft = 0;
      let origTop = 0;
      box.addEventListener("pointerdown", (e) => {
        if (!e.altKey) return;
        dragging = true;
        startX = e.pageX;
        startY = e.pageY;
        origLeft = parseFloat(box.style.left) || 0;
        origTop = parseFloat(box.style.top) || 0;
        box.setPointerCapture(e.pointerId);
        e.preventDefault();
      });
      box.addEventListener("pointermove", (e) => {
        if (!dragging) return;
        box.style.left = `${Math.max(6, origLeft + (e.pageX - startX))}px`;
        box.style.top = `${Math.max(6, origTop + (e.pageY - startY))}px`;
      });
      box.addEventListener("pointerup", (e) => {
        dragging = false;
        if (box.hasPointerCapture(e.pointerId)) box.releasePointerCapture(e.pointerId);
      });

      const isTabActive = () => !document.hidden && document.hasFocus();

      const poll = async () => {
        if (!box.isConnected) {
          stopDropletPolling();
          return;
        }
        if (!isTabActive()) {
          api.runtime.sendMessage({ type: "CAPTION_STOP" }).catch(() => {});
          return;
        }
        try {
          const res = await api.runtime.sendMessage({ type: "CAPTION_GET" });
          if (res && res.ok) {
            const txt = String(res.text || "").trim();
            if (txt) {
              if (textEl.textContent !== txt) textEl.textContent = txt;
            } else if (res.status) {
              textEl.textContent = String(res.status);
            }
          } else {
            textEl.textContent = (res && res.status) || "Open Jitendex Hover Lookup app";
          }
        } catch {
          textEl.textContent = "Open Jitendex Hover Lookup app";
        }
      };

      const onFocusOrVisibility = () => {
        if (!box.isConnected) return;
        if (isTabActive()) {
          poll();
        } else {
          api.runtime.sendMessage({ type: "CAPTION_STOP" }).catch(() => {});
        }
      };
      document.addEventListener("visibilitychange", onFocusOrVisibility);
      window.addEventListener("blur", onFocusOrVisibility);
      window.addEventListener("focus", onFocusOrVisibility);

      if (isTabActive()) {
        api.runtime.sendMessage({ type: "CAPTION_START" }).catch(() => {});
        poll();
      }
      pollTimer = setInterval(poll, 1500);
    }

    function cancelPlacement() {
      placementActive = false;
      document.documentElement.style.cursor = "";
      const hint = document.getElementById(HINT_ID);
      if (hint) hint.remove();
      document.removeEventListener("click", onPlacementClick, true);
      document.removeEventListener("keydown", onPlacementKey, true);
    }

    function onPlacementClick(e) {
      if (!placementActive) return;
      e.preventDefault();
      e.stopPropagation();
      const { clientX, clientY } = e;
      cancelPlacement();
      placeDropletAt(clientX, clientY);
    }

    function onPlacementKey(e) {
      if (e.key === "Escape") cancelPlacement();
    }

    function startPlacement() {
      if (placementActive) return;
      ensureDropletStyles();
      placementActive = true;
      document.documentElement.style.cursor = "crosshair";
      const hint = document.createElement("div");
      hint.id = HINT_ID;
      hint.textContent = "Click anywhere to place Live Captions (Esc to cancel)";
      document.documentElement.appendChild(hint);
      document.addEventListener("click", onPlacementClick, true);
      document.addEventListener("keydown", onPlacementKey, true);
    }

    api.runtime.onMessage.addListener((message, _sender, sendResponse) => {
      if (message && message.type === "START_DROPLET_PLACEMENT") {
        if (document.getElementById(DROPLET_ID)) {
          removeDroplet();
        } else {
          startPlacement();
        }
        sendResponse({ ok: true });
        return false;
      }
      return false;
    });

    window.addEventListener("beforeunload", () => {
      if (document.getElementById(DROPLET_ID)) {
        stopDropletPolling();
      }
    });
  }
})();
