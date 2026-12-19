function createScrollSync(container, config) {
  const reducedMotionQuery = window.matchMedia("(prefers-reduced-motion: reduce)");
  function captureScrollAnchor() {
    const scrollY = window.scrollY;
    if (scrollY <= 2) return { atTop: true, scrollY: 0, line: null, offsetTop: 0 };
    const candidates = container.querySelectorAll("[data-source-line]");
    for (let i = 0; i < candidates.length; i++) {
      const el = candidates[i];
      const rect = el.getBoundingClientRect();
      if (rect.bottom >= 0) {
        return { atTop: false, scrollY, line: el.getAttribute("data-source-line"), offsetTop: rect.top };
      }
    }
    return { atTop: false, scrollY, line: null, offsetTop: 0 };
  }

  function restoreScrollAnchor(anchor) {
    if (!anchor) return;
    if (anchor.atTop) { window.scrollTo(0, 0); return; }
    if (anchor.line !== null) {
      const target = container.querySelector(`[data-source-line="${CSS.escape(anchor.line)}"]`);
      if (target) {
        const delta = target.getBoundingClientRect().top - anchor.offsetTop;
        if (Math.abs(delta) > 1) window.scrollBy(0, delta);
        return;
      }
    }
    window.scrollTo(0, anchor.scrollY);
  }

  let pendingCursorLine = null;
  let cursorRafId = 0;
  let lastActiveEl = null;
  let flashTimerId = 0;
  let sourceIndex = null;

  function buildSourceIndex() {
    const entries = [];
    for (const el of container.querySelectorAll("[data-source-line]")) {
      const line = Number(el.getAttribute("data-source-line"));
      if (Number.isFinite(line)) entries.push({ line, el });
    }
    return entries;
  }

  function scrollToSourceLine(targetLine) {
    if (!config.syncScroll || !Number.isFinite(targetLine) || targetLine < 1) return;
    if (!sourceIndex) sourceIndex = buildSourceIndex();
    const entries = sourceIndex;
    if (entries.length === 0) return;

    let lo = 0, hi = entries.length - 1, idx = 0;
    while (lo <= hi) {
      const mid = (lo + hi) >> 1;
      if (entries[mid].line <= targetLine) { idx = mid; lo = mid + 1; }
      else hi = mid - 1;
    }

    const curr = entries[idx];
    const next = entries[idx + 1];
    const currTop = curr.el.getBoundingClientRect().top + window.scrollY;
    let targetY = currTop;
    if (next && next.line > curr.line && targetLine > curr.line) {
      const nextTop = next.el.getBoundingClientRect().top + window.scrollY;
      const ratio = Math.min(1, (targetLine - curr.line) / (next.line - curr.line));
      targetY = currTop + (nextTop - currTop) * ratio;
    }

    const scrollTarget = Math.max(0, Math.round(targetY - window.innerHeight * 0.3));
    if (Math.abs(window.scrollY - scrollTarget) >= 8) {
      window.scrollTo({ top: scrollTarget, behavior: reducedMotionQuery.matches ? "auto" : "smooth" });
    }

    if (lastActiveEl && lastActiveEl !== curr.el) lastActiveEl.classList.remove("prelive-cursor-active");
    curr.el.classList.add("prelive-cursor-active");
    lastActiveEl = curr.el;
    if (flashTimerId) clearTimeout(flashTimerId);
    flashTimerId = setTimeout(() => {
      if (lastActiveEl) lastActiveEl.classList.remove("prelive-cursor-active");
    }, 900);
  }

  function scheduleCursorSync(line) {
    pendingCursorLine = line;
    if (cursorRafId) return;
    cursorRafId = requestAnimationFrame(() => {
      cursorRafId = 0;
      if (pendingCursorLine !== null) {
        const lineToSync = pendingCursorLine;
        pendingCursorLine = null;
        scrollToSourceLine(lineToSync);
      }
    });
  }

  return {
    captureScrollAnchor, restoreScrollAnchor, scheduleCursorSync,
    invalidate() { sourceIndex = null; },
  };
}
