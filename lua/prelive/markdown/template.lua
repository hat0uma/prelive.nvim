local util = require("prelive.util")

--- Markdown preview HTML shell, offline GitHub-style CSS, and zero-flicker CSP-safe client JS.
--- @class prelive.markdown.Template
local M = {}

M.CSS_PATH = "/__prelive/md.css"
M.JS_PATH = "/__prelive/md.js"

--- Build a strict Content-Security-Policy header for Markdown preview pages.
--- External CSS/JS assets allow `script-src 'self'; style-src 'self'` without `unsafe-inline` or `unsafe-eval`.
--- @param opts? { allow_remote_images?: boolean }
--- @return string
function M.build_csp_header(opts)
  opts = opts or {}
  local img_src = opts.allow_remote_images == false and "'self' data:" or "'self' data: https:"
  return table.concat({
    "default-src 'none'",
    "script-src 'self'",
    "style-src 'self'",
    "img-src " .. img_src,
    "font-src 'self' data:",
    "connect-src 'self'",
    "base-uri 'none'",
    "form-action 'none'",
    "frame-ancestors 'none'",
    "object-src 'none'",
  }, "; ")
end

local CSS = [==[
:root {
  color-scheme: light dark;
  --fg-default: #1f2328;
  --fg-muted: #59636e;
  --bg-default: #ffffff;
  --bg-muted: #f6f8fa;
  --bg-neutral-muted: rgba(129, 139, 152, 0.14);
  --border-default: #d1d9e0;
  --border-muted: #d1d9e0b3;
  --accent-fg: #0969da;
  --accent-emphasis: #0969da;
  --success-fg: #1a7f37;
  --attention-fg: #9a6700;
  --danger-fg: #d1242f;
  --cursor-flash: rgba(9, 105, 218, 0.10);
  --status-bg: rgba(255, 255, 255, 0.92);
  --status-shadow: 0 2px 10px rgba(31, 35, 40, 0.12);
  --hl-comment: #6e7781;
  --hl-keyword: #cf222e;
  --hl-string: #0a3069;
  --hl-number: #0550ae;
  --hl-constant: #0550ae;
  --hl-function: #8250df;
  --hl-type: #953800;
  --hl-property: #0550ae;
  --hl-operator: #cf222e;
  --hl-tag: #116329;
  --hl-attr: #0550ae;
  --hl-added: #116329;
  --hl-deleted: #82071e;
  --hl-macro: #953800;
  --font-sans: -apple-system, BlinkMacSystemFont, "Segoe UI", "Noto Sans",
    "Hiragino Sans", "Hiragino Kaku Gothic ProN", "Yu Gothic UI", Meiryo,
    Helvetica, Arial, sans-serif;
  --font-mono: ui-monospace, SFMono-Regular, "SF Mono", Menlo, Consolas, monospace;
}

@media (prefers-color-scheme: dark) {
  :root:not([data-theme="light"]) {
    --fg-default: #e6edf3;
    --fg-muted: #9198a1;
    --bg-default: #0d1117;
    --bg-muted: #161b22;
    --bg-neutral-muted: rgba(110, 118, 129, 0.28);
    --border-default: #30363d;
    --border-muted: #21262d;
    --accent-fg: #4493f8;
    --accent-emphasis: #1f6feb;
    --success-fg: #3fb950;
    --attention-fg: #d29922;
    --danger-fg: #f85149;
    --cursor-flash: rgba(68, 147, 248, 0.16);
    --status-bg: rgba(22, 27, 34, 0.92);
    --status-shadow: 0 2px 12px rgba(0, 0, 0, 0.45);
  --hl-comment: #8b949e;
  --hl-keyword: #ff7b72;
  --hl-string: #a5d6ff;
  --hl-number: #79c0ff;
  --hl-constant: #79c0ff;
  --hl-function: #d2a8ff;
  --hl-type: #ffa657;
  --hl-property: #79c0ff;
  --hl-operator: #ff7b72;
  --hl-tag: #7ee787;
  --hl-attr: #79c0ff;
  --hl-added: #7ee787;
  --hl-deleted: #ffa198;
  --hl-macro: #ffa657;
    --hl-comment: #8b949e;
    --hl-keyword: #ff7b72;
    --hl-string: #a5d6ff;
    --hl-number: #79c0ff;
    --hl-constant: #79c0ff;
    --hl-function: #d2a8ff;
    --hl-type: #ffa657;
    --hl-property: #79c0ff;
    --hl-operator: #ff7b72;
    --hl-tag: #7ee787;
    --hl-attr: #79c0ff;
    --hl-added: #7ee787;
    --hl-deleted: #ffa198;
    --hl-macro: #ffa657;
  }
}

:root[data-theme="dark"] {
  color-scheme: dark;
  --fg-default: #e6edf3;
  --fg-muted: #9198a1;
  --bg-default: #0d1117;
  --bg-muted: #161b22;
  --bg-neutral-muted: rgba(110, 118, 129, 0.28);
  --border-default: #30363d;
  --border-muted: #21262d;
  --accent-fg: #4493f8;
  --accent-emphasis: #1f6feb;
  --success-fg: #3fb950;
  --attention-fg: #d29922;
  --danger-fg: #f85149;
  --cursor-flash: rgba(68, 147, 248, 0.16);
  --status-bg: rgba(22, 27, 34, 0.92);
  --status-shadow: 0 2px 12px rgba(0, 0, 0, 0.45);
}

:root[data-theme="light"] {
  color-scheme: light;
}

*, *::before, *::after { box-sizing: border-box; }

html {
  background-color: var(--bg-default);
  color: var(--fg-default);
  font-family: var(--font-sans);
  font-size: 16px;
  line-height: 1.6;
  scroll-padding-top: 24px;
}

body { margin: 0; padding: 0; min-height: 100vh; }

.markdown-body {
  max-width: 980px;
  margin: 0 auto;
  padding: 32px 45px 80px;
  overflow-wrap: break-word;
}

@media (max-width: 767px) {
  .markdown-body { padding: 18px 16px 64px; }
}

.markdown-body > :first-child { margin-top: 0 !important; }

.markdown-body h1, .markdown-body h2, .markdown-body h3,
.markdown-body h4, .markdown-body h5, .markdown-body h6 {
  margin-top: 24px;
  margin-bottom: 16px;
  font-weight: 600;
  line-height: 1.25;
}
.markdown-body h1 { font-size: 2em; padding-bottom: 0.3em; border-bottom: 1px solid var(--border-muted); }
.markdown-body h2 { font-size: 1.5em; padding-bottom: 0.3em; border-bottom: 1px solid var(--border-muted); }
.markdown-body h3 { font-size: 1.25em; }
.markdown-body h4 { font-size: 1em; }
.markdown-body h5 { font-size: 0.875em; }
.markdown-body h6 { font-size: 0.85em; color: var(--fg-muted); }

.markdown-body p, .markdown-body blockquote, .markdown-body ul,
.markdown-body ol, .markdown-body table, .markdown-body pre {
  margin-top: 0;
  margin-bottom: 16px;
}

.markdown-body a { color: var(--accent-fg); text-decoration: none; }
.markdown-body a:hover { text-decoration: underline; }
.markdown-body hr { height: 0.25em; margin: 24px 0; background-color: var(--border-default); border: 0; }

.markdown-body blockquote {
  margin-left: 0;
  margin-right: 0;
  padding: 0 1em;
  color: var(--fg-muted);
  border-left: 0.25em solid var(--border-default);
}
.markdown-body blockquote > :first-child { margin-top: 0; }
.markdown-body blockquote > :last-child { margin-bottom: 0; }

.markdown-body ul, .markdown-body ol { padding-left: 2em; }
.markdown-body ul ul, .markdown-body ol ol, .markdown-body ul ol, .markdown-body ol ul {
  margin-top: 0;
  margin-bottom: 0;
}
.markdown-body li + li { margin-top: 0.25em; }
.markdown-body li.task-list-item { list-style-type: none; }
.markdown-body .task-list-item-checkbox {
  margin: 0 0.45em 0.15em -1.55em;
  vertical-align: middle;
  accent-color: var(--accent-emphasis);
  pointer-events: none;
}

.markdown-body code {
  padding: 0.2em 0.4em;
  font-size: 85%;
  font-family: var(--font-mono);
  background-color: var(--bg-neutral-muted);
  border-radius: 6px;
}

.markdown-body pre {
  padding: 16px;
  overflow: auto;
  font-size: 85%;
  line-height: 1.45;
  background-color: var(--bg-muted);
  border-radius: 6px;
  border: 1px solid var(--border-muted);
}
.markdown-body pre code {
  display: inline;
  padding: 0;
  font-size: 100%;
  background: transparent;
  border: 0;
  white-space: pre;
}

/* Tree-sitter offline syntax highlight tokens */
.markdown-body .hl-comment { color: var(--hl-comment); font-style: italic; }
.markdown-body .hl-keyword { color: var(--hl-keyword); }
.markdown-body .hl-string { color: var(--hl-string); }
.markdown-body .hl-number { color: var(--hl-number); }
.markdown-body .hl-constant { color: var(--hl-constant); }
.markdown-body .hl-function { color: var(--hl-function); }
.markdown-body .hl-type { color: var(--hl-type); }
.markdown-body .hl-property { color: var(--hl-property); }
.markdown-body .hl-operator { color: var(--hl-operator); }
.markdown-body .hl-tag { color: var(--hl-tag); }
.markdown-body .hl-attr { color: var(--hl-attr); }
.markdown-body .hl-added { color: var(--hl-added); }
.markdown-body .hl-deleted { color: var(--hl-deleted); }
.markdown-body .hl-macro { color: var(--hl-macro); }

.markdown-body table {
  border-spacing: 0;
  border-collapse: collapse;
  display: block;
  width: max-content;
  max-width: 100%;
  overflow: auto;
}
.markdown-body table th { font-weight: 600; background-color: var(--bg-muted); }
.markdown-body table th, .markdown-body table td {
  padding: 6px 13px;
  border: 1px solid var(--border-default);
}
.markdown-body table tr { background-color: var(--bg-default); border-top: 1px solid var(--border-muted); }
.markdown-body table tr:nth-child(2n) { background-color: var(--bg-muted); }

.markdown-body img { max-width: 100%; height: auto; border-radius: 6px; }

.prelive-cursor-active {
  background-color: var(--cursor-flash);
  border-radius: 4px;
  transition: background-color 0.6s ease-out;
}

.prelive-controls {
  position: fixed;
  right: 16px;
  bottom: 16px;
  z-index: 9999;
  display: inline-flex;
  align-items: center;
  gap: 6px;
}

.prelive-theme-btn {
  display: inline-flex;
  align-items: center;
  gap: 4px;
  padding: 5px 10px;
  border-radius: 999px;
  border: 1px solid var(--border-default);
  background: var(--status-bg);
  color: var(--fg-muted);
  font-family: var(--font-sans);
  font-size: 12px;
  line-height: 1;
  box-shadow: var(--status-shadow);
  cursor: pointer;
  user-select: none;
  opacity: 0.38;
  transition: opacity 0.25s ease, color 0.2s ease, border-color 0.2s ease;
}
.prelive-theme-btn:hover,
.prelive-theme-btn:focus-visible {
  opacity: 1;
  color: var(--fg-default);
  border-color: var(--accent-fg);
  outline: none;
}

.prelive-status {
  display: inline-flex;
  align-items: center;
  gap: 6px;
  padding: 5px 10px;
  border-radius: 999px;
  border: 1px solid var(--border-default);
  background: var(--status-bg);
  color: var(--fg-muted);
  font-size: 12px;
  line-height: 1;
  box-shadow: var(--status-shadow);
  user-select: none;
  pointer-events: none;
  opacity: 0.92;
  transition: opacity 0.35s ease;
}
.prelive-status[data-state="connected"] { opacity: 0.28; }
.prelive-status-dot { width: 7px; height: 7px; border-radius: 50%; background-color: var(--fg-muted); }
.prelive-status[data-state="connected"] .prelive-status-dot { background-color: var(--success-fg); }
.prelive-status[data-state="reconnecting"] .prelive-status-dot { background-color: var(--attention-fg); }
.prelive-status[data-state="disconnected"] .prelive-status-dot { background-color: var(--danger-fg); }

@media print {
  .prelive-controls { display: none !important; }
  .markdown-body { max-width: none; padding: 0; }
}
]==]

local JS = [==[
(() => {
  "use strict";

  const root = document.getElementById("prelive-root");
  const container = document.getElementById("markdown-body");
  const statusEl = document.getElementById("prelive-status");
  const statusTextEl = document.getElementById("prelive-status-text");
  const themeBtn = document.getElementById("prelive-theme-toggle");
  if (!root || !container) return;

  // Theme switcher (Auto / Light / Dark) persisted in localStorage
  const THEME_STORAGE_KEY = "prelive-md-theme";
  const THEME_ORDER = ["auto", "light", "dark"];
  const THEME_LABELS = { auto: "◐ Auto", light: "☀ Light", dark: "☾ Dark" };

  function readSavedTheme() {
    try {
      const saved = window.localStorage.getItem(THEME_STORAGE_KEY);
      if (saved === "auto" || saved === "light" || saved === "dark") return saved;
    } catch (_err) {}
    const initial = document.documentElement.dataset.theme;
    return (initial === "light" || initial === "dark") ? initial : "auto";
  }

  function applyTheme(mode, persist) {
    if (mode === "light" || mode === "dark") {
      document.documentElement.dataset.theme = mode;
    } else {
      delete document.documentElement.dataset.theme;
      mode = "auto";
    }
    if (themeBtn) {
      themeBtn.textContent = THEME_LABELS[mode];
      themeBtn.dataset.themeMode = mode;
      themeBtn.setAttribute("aria-label", `Theme: ${mode} (click to switch)`);
    }
    if (persist) {
      try { window.localStorage.setItem(THEME_STORAGE_KEY, mode); } catch (_err) {}
    }
  }

  let currentTheme = readSavedTheme();
  applyTheme(currentTheme, false);
  if (themeBtn) {
    themeBtn.addEventListener("click", () => {
      const idx = THEME_ORDER.indexOf(currentTheme);
      currentTheme = THEME_ORDER[(idx + 1) % THEME_ORDER.length];
      applyTheme(currentTheme, true);
    });
  }

  const config = {
    eventsUrl: root.dataset.eventsUrl || "",
    fragmentUrl: root.dataset.fragmentUrl || "",
    syncScroll: root.dataset.syncScroll !== "false",
  };

  let lastEtag = root.dataset.etag || "";
  const reducedMotionQuery = window.matchMedia("(prefers-reduced-motion: reduce)");

  function setStatus(state, label) {
    if (!statusEl || !statusTextEl) return;
    statusEl.dataset.state = state;
    statusTextEl.textContent = label;
  }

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

  function syncAttributes(oldEl, newEl) {
    for (let i = oldEl.attributes.length - 1; i >= 0; i--) {
      const name = oldEl.attributes[i].name;
      if (name === "open" && oldEl.tagName === "DETAILS") continue;
      if (!newEl.hasAttribute(name)) oldEl.removeAttribute(name);
    }
    for (let i = 0; i < newEl.attributes.length; i++) {
      const { name, value } = newEl.attributes[i];
      if (oldEl.getAttribute(name) !== value) oldEl.setAttribute(name, value);
    }
  }

  function morphNode(oldNode, newNode) {
    if (oldNode.nodeType !== newNode.nodeType ||
        (oldNode.nodeType === Node.ELEMENT_NODE && oldNode.tagName !== newNode.tagName)) {
      oldNode.replaceWith(newNode.cloneNode(true));
      return;
    }
    if (oldNode.nodeType === Node.TEXT_NODE || oldNode.nodeType === Node.COMMENT_NODE) {
      if (oldNode.nodeValue !== newNode.nodeValue) oldNode.nodeValue = newNode.nodeValue;
      return;
    }
    if (oldNode.nodeType !== Node.ELEMENT_NODE) return;
    if (oldNode.isEqualNode(newNode)) return;

    const keepScroll = oldNode.tagName === "PRE" || oldNode.tagName === "TABLE";
    const prevScrollLeft = keepScroll ? oldNode.scrollLeft : 0;
    syncAttributes(oldNode, newNode);
    morphChildren(oldNode, newNode);
    if (keepScroll && prevScrollLeft > 0) oldNode.scrollLeft = prevScrollLeft;
  }

  function morphChildren(oldParent, newParent) {
    const oldNodes = Array.from(oldParent.childNodes);
    const newNodes = Array.from(newParent.childNodes);
    const maxLen = Math.max(oldNodes.length, newNodes.length);
    for (let i = 0; i < maxLen; i++) {
      if (!newNodes[i] && oldNodes[i]) oldNodes[i].remove();
      else if (newNodes[i] && !oldNodes[i]) oldParent.appendChild(newNodes[i].cloneNode(true));
      else if (oldNodes[i] && newNodes[i]) morphNode(oldNodes[i], newNodes[i]);
    }
  }

  let isFetching = false;
  let pendingUpdate = false;
  let rafApplyId = 0;

  async function fetchAndPatch() {
    if (!config.fragmentUrl) return;
    if (isFetching) { pendingUpdate = true; return; }
    isFetching = true;
    pendingUpdate = false;

    try {
      const headers = { Accept: "text/html" };
      if (lastEtag) headers["If-None-Match"] = lastEtag;
      const res = await fetch(config.fragmentUrl, { method: "GET", cache: "no-store", headers });
      if (res.status === 304) return;
      if (!res.ok) return;
      const nextEtag = res.headers.get("ETag");
      if (nextEtag) lastEtag = nextEtag;

      const html = await res.text();
      const doc = new DOMParser().parseFromString(`<div id="__prelive_tmp__">${html}</div>`, "text/html");
      const nextRoot = doc.getElementById("__prelive_tmp__");
      if (!nextRoot) return;

      if (rafApplyId) cancelAnimationFrame(rafApplyId);
      rafApplyId = requestAnimationFrame(() => {
        rafApplyId = 0;
        const anchor = captureScrollAnchor();
        morphChildren(container, nextRoot);
        restoreScrollAnchor(anchor);
      });
    } catch (_err) {
      // Non-fatal; next event or reconnect will recover
    } finally {
      isFetching = false;
      if (pendingUpdate) fetchAndPatch();
    }
  }

  let pendingCursorLine = null;
  let cursorRafId = 0;
  let lastActiveEl = null;
  let flashTimerId = 0;

  function scrollToSourceLine(targetLine) {
    if (!config.syncScroll || !Number.isFinite(targetLine) || targetLine < 1) return;
    const nodes = container.querySelectorAll("[data-source-line]");
    const entries = [];
    for (let i = 0; i < nodes.length; i++) {
      const n = Number(nodes[i].getAttribute("data-source-line"));
      if (Number.isFinite(n)) entries.push({ line: n, el: nodes[i] });
    }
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

  const BACKOFF_BASE_MS = 500;
  const BACKOFF_MAX_MS = 15000;
  let eventSource = null;
  let retryAttempt = 0;
  let retryTimerId = 0;
  let shutdown = false;

  function closeEventSource() {
    if (eventSource) { eventSource.close(); eventSource = null; }
  }

  function scheduleReconnect() {
    if (shutdown || retryTimerId) return;
    const exp = Math.min(BACKOFF_MAX_MS, BACKOFF_BASE_MS * Math.pow(2, retryAttempt));
    const delay = Math.round(exp * (0.8 + Math.random() * 0.4));
    retryAttempt = Math.min(retryAttempt + 1, 10);
    setStatus("reconnecting", `Reconnecting (${(delay / 1000).toFixed(1)}s)`);
    retryTimerId = setTimeout(() => { retryTimerId = 0; connect(); }, delay);
  }

  function connect() {
    if (shutdown || !config.eventsUrl) return;
    closeEventSource();
    const es = new EventSource(config.eventsUrl);
    eventSource = es;

    es.addEventListener("open", () => {
      const wasReconnect = retryAttempt > 0;
      retryAttempt = 0;
      setStatus("connected", "Live");
      if (wasReconnect) fetchAndPatch();
    });

    es.addEventListener("reload", () => {
      fetchAndPatch();
    });

    es.addEventListener("cursor", (ev) => {
      try {
        const payload = JSON.parse(ev.data || "{}");
        if (typeof payload.line === "number") scheduleCursorSync(payload.line);
      } catch (_err) {}
    });

    es.addEventListener("shutdown", () => {
      shutdown = true;
      closeEventSource();
      setStatus("disconnected", "Stopped");
    });

    es.addEventListener("error", () => {
      closeEventSource();
      scheduleReconnect();
    });
  }

  window.addEventListener("pagehide", closeEventSource);
  document.addEventListener("visibilitychange", () => {
    if (!document.hidden && !eventSource && !shutdown) {
      if (retryTimerId) { clearTimeout(retryTimerId); retryTimerId = 0; }
      retryAttempt = 0;
      connect();
    }
  });

  setStatus("reconnecting", "Connecting");
  connect();
})();
]==]

--- Return embedded CSS stylesheet.
--- @return string
function M.get_css()
  return CSS
end

--- Return embedded client JS.
--- @return string
function M.get_js()
  return JS
end

--- Render full HTML document wrapping a rendered Markdown fragment.
--- @param opts { title: string, body_html: string, events_url: string, fragment_url: string, etag?: string, theme?: string, sync_scroll?: boolean }
--- @return string
function M.render_page(opts)
  local title = util.escape_html(opts.title or "Markdown Preview")
  local theme_attr = (opts.theme == "light" or opts.theme == "dark")
      and (' data-theme="' .. opts.theme .. '"')
    or ""
  local events_url = util.escape_html(opts.events_url or "")
  local fragment_url = util.escape_html(opts.fragment_url or "")
  local etag = util.escape_html(opts.etag or "")
  local sync_scroll = opts.sync_scroll == false and "false" or "true"

  return table.concat({
    "<!DOCTYPE html>\n",
    '<html lang="en"', theme_attr, ">\n",
    "<head>\n",
    '  <meta charset="utf-8">\n',
    '  <meta name="viewport" content="width=device-width, initial-scale=1">\n',
    "  <title>", title, "</title>\n",
    '  <link rel="stylesheet" href="', M.CSS_PATH, '">\n',
    '  <script src="', M.JS_PATH, '" defer></script>\n',
    "</head>\n",
    '<body id="prelive-root" data-events-url="', events_url,
    '" data-fragment-url="', fragment_url,
    '" data-etag="', etag,
    '" data-sync-scroll="', sync_scroll, '">\n',
    '  <article id="markdown-body" class="markdown-body">\n',
    opts.body_html or "",
    "\n  </article>\n",
    '  <div class="prelive-controls">\n',
    '    <button id="prelive-theme-toggle" class="prelive-theme-btn" type="button" aria-label="Switch theme">Auto</button>\n',
    '    <div id="prelive-status" class="prelive-status" data-state="reconnecting" aria-live="polite">',
    '<span class="prelive-status-dot"></span><span id="prelive-status-text">Connecting</span></div>\n',
    '  </div>\n',
    "</body>\n",
    "</html>\n",
  })
end

return M

-- vim:ts=2:sts=2:sw=2:et:ai:si:sta:
