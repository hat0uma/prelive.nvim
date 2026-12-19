(() => {
  "use strict";

  const root = document.getElementById("prelive-root");
  const container = document.getElementById("markdown-body");
  const statusEl = document.getElementById("prelive-status");
  const statusTextEl = document.getElementById("prelive-status-text");
  const themeBtn = document.getElementById("prelive-theme-toggle");
  if (!root || !container) return;

  const config = {
    eventsUrl: root.dataset.eventsUrl || "",
    fragmentUrl: root.dataset.fragmentUrl || "",
    syncScroll: root.dataset.syncScroll !== "false",
    mermaidSrc: root.dataset.mermaidSrc || "",
    docPath: root.dataset.docPath || "",
  };

  let lastEtag = root.dataset.etag || "";
  let currentGen = (() => {
    const m = config.eventsUrl.match(/[?&]gen=([^&]+)/);
    return m ? decodeURIComponent(m[1]) : null;
  })();
  const reducedMotionQuery = window.matchMedia("(prefers-reduced-motion: reduce)");
  const darkSchemeQuery = window.matchMedia("(prefers-color-scheme: dark)");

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

  let missingNotice = null;
  let missingRetry = 0;
  function setStatus(state, label) {
    if (!statusEl || !statusTextEl) return;
    if (missingNotice && state === "connected") {
      state = "missing";
      label = "File missing";
    }
    statusEl.dataset.state = state;
    statusTextEl.textContent = label;
  }

  // ---------------------------------------------------------------------------
  // Lazy Mermaid loader, WeakMap cache, and serialized renderer
  // ---------------------------------------------------------------------------
  const mermaidState = new WeakMap();
  let mermaidSeq = 0;
  let mermaidLoadPromise = null;
  let isRenderingMermaid = false;
  let pendingMermaidRender = false;
  let lastInitializedTheme = null;

  function diagramTheme() {
    const fixed = root.dataset.mermaidTheme;
    if (fixed && fixed !== "auto") return fixed;
    const attr = document.documentElement.dataset.theme;
    if (attr === "dark") return "dark";
    if (attr === "light") return "default";
    return darkSchemeQuery.matches ? "dark" : "default";
  }

  function ensureMermaidLoaded() {
    if (typeof window.mermaid !== "undefined" && typeof window.mermaid.render === "function") {
      return Promise.resolve(window.mermaid);
    }
    if (!config.mermaidSrc) {
      return Promise.resolve(null);
    }
    if (mermaidLoadPromise) {
      return mermaidLoadPromise;
    }
    mermaidLoadPromise = new Promise((resolve) => {
      const script = document.createElement("script");
      script.src = config.mermaidSrc;
      script.async = true;
      script.addEventListener("load", () => {
        if (typeof window.mermaid !== "undefined" && typeof window.mermaid.render === "function") {
          resolve(window.mermaid);
        } else {
          script.remove();
          mermaidLoadPromise = null;
          resolve(null);
        }
      });
      script.addEventListener("error", () => {
        script.remove();
        mermaidLoadPromise = null;
        resolve(null);
      });
      document.head.appendChild(script);
    });
    return mermaidLoadPromise;
  }

  let diagramViewer = null;

  async function exportDiagram(original, width, height, format) {
    const svg = original.cloneNode(true);
    svg.style.maxWidth = "none";
    svg.setAttribute("width", Math.ceil(width));
    svg.setAttribute("height", Math.ceil(height));
    const xml = new XMLSerializer().serializeToString(svg);
    let blob = new Blob([xml], { type: "image/svg+xml;charset=utf-8" });
    if (format === "png") {
      const image = new Image();
      image.src = "data:image/svg+xml;charset=utf-8," + encodeURIComponent(xml);
      await image.decode();
      // Bound bitmap memory for very large diagrams.
      const scale = Math.min(2, 8192 / Math.max(width, height), Math.sqrt(16000000 / (width * height)));
      const canvas = document.createElement("canvas");
      canvas.width = Math.ceil(width * scale);
      canvas.height = Math.ceil(height * scale);
      const ctx = canvas.getContext("2d");
      ctx.fillStyle = getComputedStyle(original.parentNode).backgroundColor;
      ctx.fillRect(0, 0, canvas.width, canvas.height);
      ctx.drawImage(image, 0, 0, canvas.width, canvas.height);
      blob = await new Promise(resolve => canvas.toBlob(resolve, "image/png"));
    }
    const link = document.createElement("a");
    link.href = URL.createObjectURL(blob);
    link.download = "diagram." + format;
    link.click();
    setTimeout(() => URL.revokeObjectURL(link.href), 30000);
  }

  function openDiagram(box) {
    const original = box.querySelector("svg");
    if (!original || diagramViewer?.dialog.open) return;
    const dialog = document.createElement("dialog");
    dialog.className = "prelive-viewer";
    dialog.setAttribute("aria-label", "Mermaid diagram");
    dialog.innerHTML = `
      <div class="prelive-viewer-tools">
        <button type="button" aria-label="Zoom out">−</button>
        <button type="button" aria-label="Reset zoom">100%</button>
        <button type="button" aria-label="Zoom in">+</button>
        <button type="button" aria-label="Fit diagram">Fit</button>
        <button type="button" aria-label="Download SVG">SVG</button>
        <button type="button" aria-label="Download PNG">PNG</button>
        <button type="button" aria-label="Close diagram" autofocus>Close</button>
      </div>
      <div class="prelive-viewport" tabindex="0"><div></div></div>`;
    const viewport = dialog.querySelector(".prelive-viewport");
    const [minus, reset, plus, fit, saveSvg, savePng, close] = dialog.querySelectorAll("button");
    // Isolate Mermaid's style rules and marker IDs from the inline diagram.
    const svg = original.cloneNode(true);
    viewport.firstElementChild.attachShadow({ mode: "open" }).append(svg);
    svg.style.maxWidth = "none";
    svg.style.display = "block";
    const width = original.viewBox.baseVal.width || original.getBoundingClientRect().width;
    const height = original.viewBox.baseVal.height || original.getBoundingClientRect().height;
    let scale = 1;
    function zoom(next, x = viewport.clientWidth / 2, y = viewport.clientHeight / 2) {
      const ratio = Math.min(8, Math.max(0.01, next));
      const left = (viewport.scrollLeft + x - Math.max(0, (viewport.clientWidth - width * scale) / 2)) / scale;
      const top = (viewport.scrollTop + y - Math.max(0, (viewport.clientHeight - height * scale) / 2)) / scale;
      scale = ratio;
      svg.style.width = width * scale + "px";
      svg.style.height = height * scale + "px";
      viewport.scrollLeft = left * scale - x;
      viewport.scrollTop = top * scale - y;
      reset.textContent = Math.round(scale * 100) + "%";
    }
    minus.onclick = () => zoom(scale / 1.25);
    plus.onclick = () => zoom(scale * 1.25);
    reset.onclick = () => zoom(1);
    fit.onclick = () => zoom(Math.min(viewport.clientWidth / width, viewport.clientHeight / height, 1));
    close.onclick = () => dialog.close();
    for (const button of [saveSvg, savePng]) {
      const label = button.textContent;
      button.onclick = async () => {
        button.disabled = true;
        try {
          await exportDiagram(original, width, height, label.toLowerCase());
        } catch (_err) {
          button.textContent = "Failed";
          setTimeout(() => { button.textContent = label; }, 2000);
        } finally {
          button.disabled = false;
        }
      };
    }
    viewport.addEventListener("wheel", (event) => {
      if (event.ctrlKey || !event.deltaY) return;
      event.preventDefault();
      const rect = viewport.getBoundingClientRect();
      zoom(scale * (event.deltaY < 0 ? 1.15 : 1 / 1.15), event.clientX - rect.left, event.clientY - rect.top);
    }, { passive: false });
    viewport.onpointerdown = (event) => {
      if (event.button !== 0 || event.pointerType === "touch") return;
      event.preventDefault();
      viewport.setPointerCapture(event.pointerId);
      const x = viewport.scrollLeft + event.clientX;
      const y = viewport.scrollTop + event.clientY;
      viewport.onpointermove = (move) => {
        viewport.scrollLeft = x - move.clientX;
        viewport.scrollTop = y - move.clientY;
      };
    };
    viewport.onlostpointercapture = () => { viewport.onpointermove = null; };
    dialog.onclose = () => {
      dialog.remove();
      if (diagramViewer?.dialog === dialog) diagramViewer = null;
    };
    document.body.append(dialog);
    diagramViewer = { dialog, original };
    dialog.showModal();
    zoom(1);
  }

  function closeStaleViewer() {
    if (diagramViewer && !diagramViewer.original.isConnected) diagramViewer.dialog.close();
  }

  function clearMermaidOutput(wrap) {
    delete wrap.dataset.mermaidRendered;
    mermaidState.delete(wrap);
    const oldSvg = wrap.querySelector(".prelive-mermaid-svg");
    if (oldSvg) oldSvg.remove();
    closeStaleViewer();
    const oldErr = wrap.querySelector(".prelive-mermaid-error");
    if (oldErr) oldErr.remove();
  }

  function isMermaidRenderStale(wrap, pre, source, themeName) {
    const latestTheme = diagramTheme();
    const latestSource = pre.isConnected ? (pre.textContent || "").trim() : "";
    return !wrap.isConnected || !pre.isConnected || latestSource !== source || latestTheme !== themeName;
  }

  async function renderMermaidBlocks() {
    if (!config.mermaidSrc) return;
    const initialBlocks = container.querySelectorAll(".prelive-mermaid");
    if (initialBlocks.length === 0) return;

    if (isRenderingMermaid) {
      pendingMermaidRender = true;
      return;
    }
    isRenderingMermaid = true;
    pendingMermaidRender = false;

    try {
      const wasLoaded = typeof window.mermaid !== "undefined" && typeof window.mermaid.render === "function";
      const mermaidLib = wasLoaded ? window.mermaid : await ensureMermaidLoaded();
      const currentBlocks = wasLoaded ? initialBlocks : container.querySelectorAll(".prelive-mermaid");
      if (currentBlocks.length === 0) return;

      if (!mermaidLib) {
        for (let i = 0; i < currentBlocks.length; i++) {
          const wrap = currentBlocks[i];
          const pre = wrap.querySelector("pre.mermaid");
          if (!pre) continue;
          clearMermaidOutput(wrap);
          const errBox = document.createElement("div");
          errBox.className = "prelive-mermaid-error";
          errBox.textContent = "Mermaid load error: failed to load Mermaid library.";
          wrap.insertBefore(errBox, pre);
        }
        return;
      }

      const themeName = diagramTheme();
      if (lastInitializedTheme !== themeName) {
        try {
          mermaidLib.initialize({
            startOnLoad: false,
            securityLevel: "strict",
            suppressErrorRendering: true,
            theme: themeName,
          });
          lastInitializedTheme = themeName;
        } catch (_err) {
          return;
        }
      }

      for (let i = 0; i < currentBlocks.length; i++) {
        const wrap = currentBlocks[i];
        const pre = wrap.querySelector("pre.mermaid");
        if (!pre) continue;

        const source = (pre.textContent || "").trim();
        if (!source) {
          clearMermaidOutput(wrap);
          continue;
        }

        const renderKey = `${themeName}:${pre.textContent}`;
        const prevState = mermaidState.get(wrap);
        if (prevState?.key === renderKey && prevState.error && prevState.error.isConnected) {
          prevState.error.textContent = formatDiagramError(wrap, pre, source, prevState.message);
          continue;
        }
        if (prevState && prevState.key === renderKey && wrap.querySelector(".prelive-mermaid-svg")) {
          wrap.dataset.mermaidRendered = "true";
          continue;
        }

        const prevErr = wrap.querySelector(".prelive-mermaid-error");
        if (prevErr) prevErr.remove();

        try {
          mermaidSeq += 1;
          const id = `prelive-mermaid-${mermaidSeq}`;
          const result = await mermaidLib.render(id, source);

          // Discard stale async render if DOM or theme changed while awaiting
          if (isMermaidRenderStale(wrap, pre, source, themeName)) {
            pendingMermaidRender = true;
            continue;
          }

          let svgBox = wrap.querySelector(".prelive-mermaid-svg");
          if (!svgBox) {
            svgBox = document.createElement("div");
            svgBox.className = "prelive-mermaid-svg";
            svgBox.setAttribute("role", "button");
            svgBox.setAttribute("aria-label", "Enlarge Mermaid diagram");
            svgBox.setAttribute("aria-haspopup", "dialog");
            svgBox.tabIndex = 0;
            svgBox.onclick = () => openDiagram(svgBox);
            svgBox.onkeydown = (event) => {
              if (event.key === "Enter" || event.key === " ") {
                event.preventDefault();
                openDiagram(svgBox);
              }
            };
            wrap.insertBefore(svgBox, pre);
          }
          svgBox.innerHTML = result.svg;
          closeStaleViewer();
          wrap.dataset.mermaidRendered = "true";
          mermaidState.set(wrap, { key: renderKey });
        } catch (err) {
          if (isMermaidRenderStale(wrap, pre, source, themeName)) {
            pendingMermaidRender = true;
            continue;
          }
          clearMermaidOutput(wrap);
          const errBox = document.createElement("div");
          errBox.className = "prelive-mermaid-error";
          const message = err?.message || String(err);
          errBox.textContent = formatDiagramError(wrap, pre, source, message);
          if (/parse error|syntax error|lexical error|unknown diagram|no diagram type/i.test(message)) {
            mermaidState.set(wrap, { key: renderKey, error: errBox, message });
          }
          wrap.insertBefore(errBox, pre);
        }
      }
    } finally {
      isRenderingMermaid = false;
      if (pendingMermaidRender) {
        renderMermaidBlocks();
      }
    }
  }

  function formatDiagramError(wrap, pre, source, message) {
    const line = Number(message.match(/\bline\s+(\d+)/i)?.[1]);
    const fence = Number(wrap.dataset.sourceLine);
    let location = "";
    if (line > 0 && fence > 0) {
      // Mermaid trims input and can report the line after EOF for incomplete syntax.
      const leading = pre.textContent.match(/^\s*/)[0].split("\n").length - 1;
      const offset = Math.min(line, source.split("\n").length);
      location = ` near Markdown line ${fence + leading + offset}`;
    }
    return `Mermaid syntax error${location}: ${message}`;
  }

  if (themeBtn) {
    themeBtn.addEventListener("click", () => {
      const idx = THEME_ORDER.indexOf(currentTheme);
      currentTheme = THEME_ORDER[(idx + 1) % THEME_ORDER.length];
      applyTheme(currentTheme, true);
      renderMermaidBlocks();
    });
  }

  if (darkSchemeQuery && typeof darkSchemeQuery.addEventListener === "function") {
    darkSchemeQuery.addEventListener("change", () => {
      if (!document.documentElement.dataset.theme) {
        renderMermaidBlocks();
      }
    });
  }

  // ---------------------------------------------------------------------------
  // Scroll anchor capture & DOM morphing
  // ---------------------------------------------------------------------------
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
    const isMermaidWrap = oldEl.classList.contains("prelive-mermaid") && newEl.classList.contains("prelive-mermaid");
    for (let i = oldEl.attributes.length - 1; i >= 0; i--) {
      const name = oldEl.attributes[i].name;
      if (name === "open" && oldEl.tagName === "DETAILS") continue;
      if (isMermaidWrap && (name === "data-mermaid-rendered" || name === "data-show-source")) continue;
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
    // Do not reuse a Mermaid container when it changes into a non-Mermaid element,
    // otherwise rendered SVG/error siblings and data-mermaid-rendered would remain.
    const oldIsMermaid = oldNode.classList.contains("prelive-mermaid") || oldNode.hasAttribute("data-mermaid-rendered");
    const newIsMermaid = newNode.classList.contains("prelive-mermaid");
    if (oldIsMermaid && !newIsMermaid) {
      mermaidState.delete(oldNode);
      oldNode.replaceWith(newNode.cloneNode(true));
      return;
    }
    if (oldNode.isEqualNode(newNode)) return;

    const keepScroll = oldNode.tagName === "PRE" || oldNode.tagName === "TABLE";
    const prevScrollLeft = keepScroll ? oldNode.scrollLeft : 0;
    syncAttributes(oldNode, newNode);
    morphChildren(oldNode, newNode);
    if (keepScroll && prevScrollLeft > 0) oldNode.scrollLeft = prevScrollLeft;
  }

  function morphChildren(oldParent, newParent) {
    const oldNodes = Array.from(oldParent.childNodes).filter(
      (n) => !(n.nodeType === Node.ELEMENT_NODE && (n.classList.contains("prelive-copy-btn") || n.classList.contains("prelive-diagram-tools") || n.classList.contains("prelive-mermaid-svg") || n.classList.contains("prelive-mermaid-error")))
    );
    const newNodes = Array.from(newParent.childNodes);
    // Match sibling diagrams by source in document order, including duplicates.
    // Keep the ordinary positional path cheap for nodes without diagrams.
    const isDiagram = n => n.nodeType === Node.ELEMENT_NODE && n.classList.contains("prelive-mermaid");
    if (oldNodes.some(isDiagram)) {
      const bySource = new Map();
      for (let i = oldNodes.length - 1; i >= 0; i--) {
        const node = oldNodes[i];
        if (!isDiagram(node)) continue;
        const key = node.querySelector("pre.mermaid")?.textContent;
        if (!bySource.has(key)) bySource.set(key, []);
        bySource.get(key).push(node);
      }
      const matches = newNodes.map(node => isDiagram(node)
        ? bySource.get(node.querySelector("pre.mermaid")?.textContent)?.pop() : null);
      const reserved = new Set(matches.filter(Boolean));
      const moved = new Set();
      let cursor = 0;
      for (let i = 0; i < newNodes.length; i++) {
        while (moved.has(oldNodes[cursor])) cursor++;
        const current = oldNodes[cursor];
        const match = matches[i];
        if (match && match !== current) {
          oldParent.insertBefore(match, current || null);
          moved.add(match);
          morphNode(match, newNodes[i]);
        } else if (!current || (!match && reserved.has(current))) {
          oldParent.insertBefore(newNodes[i].cloneNode(true), current || null);
        } else {
          morphNode(current, newNodes[i]);
          cursor++;
        }
      }
      for (; cursor < oldNodes.length; cursor++) {
        if (!moved.has(oldNodes[cursor])) oldNodes[cursor].remove();
      }
      return;
    }
    const maxLen = Math.max(oldNodes.length, newNodes.length);
    for (let i = 0; i < maxLen; i++) {
      if (!newNodes[i]) oldNodes[i].remove();
      else if (!oldNodes[i]) oldParent.appendChild(newNodes[i].cloneNode(true));
      else morphNode(oldNodes[i], newNodes[i]);
    }
  }

  let isFetching = false;
  let pendingUpdate = false;
  let rafApplyId = 0;

  function markMissing() {
    if (rafApplyId) cancelAnimationFrame(rafApplyId);
    rafApplyId = 0;
    if (missingNotice) return;
    diagramViewer?.dialog.close();
    missingNotice = document.createElement("p");
    missingNotice.className = "markdown-body";
    missingNotice.setAttribute("role", "status");
    missingNotice.textContent = "File not found. Waiting for it to be restored…";
    container.before(missingNotice);
    container.hidden = true;
    if (statusEl?.dataset.state === "connected") setStatus("connected", "Live");
  }

  function clearMissing() {
    if (!missingNotice) return;
    missingNotice.remove();
    missingNotice = null;
    container.hidden = false;
    if (statusEl?.dataset.state === "missing") setStatus("connected", "Live");
  }

  async function fetchAndPatch() {
    if (!config.fragmentUrl) return;
    if (isFetching) { pendingUpdate = true; return; }
    clearTimeout(missingRetry);
    isFetching = true;
    pendingUpdate = false;

    try {
      const headers = { Accept: "text/html" };
      if (lastEtag) headers["If-None-Match"] = lastEtag;
      const res = await fetch(config.fragmentUrl, { method: "GET", cache: "no-store", headers });
      if (res.status === 404) return markMissing();
      if (res.status === 304) return clearMissing();
      if (!res.ok) return;
      const getHeader = (name) => (res.headers && typeof res.headers.get === "function" ? res.headers.get(name) : null);
      const isFragment = getHeader("X-Prelive-Fragment") === "1";
      const nextEtag = getHeader("ETag");

      const html = await res.text();
      if (!isFragment || /^\s*<!doctype\s+html/i.test(html) || /^\s*<html[\s>]/i.test(html)) {
        if (typeof location !== "undefined" && typeof location.reload === "function") {
          location.reload();
        }
        return;
      }
      const doc = new DOMParser().parseFromString(`<div id="__prelive_tmp__">${html}</div>`, "text/html");
      const nextRoot = doc.getElementById("__prelive_tmp__");
      if (!nextRoot) return;

      if (rafApplyId) cancelAnimationFrame(rafApplyId);
      rafApplyId = requestAnimationFrame(() => {
        rafApplyId = 0;
        clearMissing();
        const anchor = captureScrollAnchor();
        morphChildren(container, nextRoot);
        closeStaleViewer();
        if (nextEtag) lastEtag = nextEtag;
        enhanceCodeBlocks();
        renderMermaidBlocks();
        restoreScrollAnchor(anchor);
      });
    } catch (_err) {
      // Non-fatal; next event or reconnect will recover
    } finally {
      isFetching = false;
      if (pendingUpdate) fetchAndPatch();
      else if (missingNotice && !shutdown && !document.hidden) {
        // Missing files eventually age out of the server's watcher.
        missingRetry = setTimeout(() => {
          if (missingNotice && !shutdown && !document.hidden) fetchAndPatch();
        }, 5000);
      }
    }
  }

  // ---------------------------------------------------------------------------
  // Cursor-line scroll sync
  // ---------------------------------------------------------------------------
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

  // ---------------------------------------------------------------------------
  // SSE connection with exponential backoff + jitter
  // ---------------------------------------------------------------------------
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

  function buildEventsUrl() {
    if (!config.eventsUrl) return "";
    if (currentGen === null) return config.eventsUrl;
    if (/[?&]gen=/.test(config.eventsUrl)) {
      return config.eventsUrl.replace(/([?&]gen=)[^&]*/, `$1${encodeURIComponent(currentGen)}`);
    }
    const sep = config.eventsUrl.includes("?") ? "&" : "?";
    return `${config.eventsUrl}${sep}gen=${encodeURIComponent(currentGen)}`;
  }

  function connect() {
    if (shutdown || !config.eventsUrl || document.hidden) return;
    closeEventSource();
    const es = new EventSource(buildEventsUrl());
    eventSource = es;

    es.addEventListener("open", () => {
      const wasReconnect = retryAttempt > 0;
      retryAttempt = 0;
      setStatus("connected", "Live");
      if (wasReconnect) fetchAndPatch();
    });

    es.addEventListener("reload", (ev) => {
      const nextGen = (ev && (ev.lastEventId || ev.data)) || "";
      if (nextGen) currentGen = String(nextGen);
      fetchAndPatch();
    });

    es.addEventListener("cursor", (ev) => {
      try {
        const payload = JSON.parse(ev.data || "{}");
        if (typeof payload.doc === "string" && payload.doc && config.docPath && payload.doc !== config.docPath) {
          return;
        }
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
      if (!document.hidden) scheduleReconnect();
    });
  }

  window.addEventListener("pagehide", closeEventSource);
  window.addEventListener("pageshow", (ev) => {
    if (ev && ev.persisted && !shutdown) {
      if (retryTimerId) { clearTimeout(retryTimerId); retryTimerId = 0; }
      retryAttempt = 0;
      connect();
      fetchAndPatch();
    }
  });
  document.addEventListener("visibilitychange", () => {
    if (document.hidden) {
      if (retryTimerId) { clearTimeout(retryTimerId); retryTimerId = 0; }
      closeEventSource();
    } else if (!eventSource && !shutdown) {
      if (retryTimerId) { clearTimeout(retryTimerId); retryTimerId = 0; }
      retryAttempt = 0;
      connect();
      fetchAndPatch();
    }
  });

  // ---------------------------------------------------------------------------
  // Code block hover copy button
  // ---------------------------------------------------------------------------
  async function copyText(text) {
    if (navigator.clipboard && typeof navigator.clipboard.writeText === "function") {
      await navigator.clipboard.writeText(text);
      return;
    }
    const ta = document.createElement("textarea");
    ta.value = text;
    ta.setAttribute("readonly", "");
    ta.style.position = "fixed";
    ta.style.opacity = "0";
    document.body.appendChild(ta);
    ta.select();
    document.execCommand("copy");
    ta.remove();
  }

  function copyButton(label, readText) {
    const btn = document.createElement("button");
    btn.type = "button";
    btn.textContent = "Copy";
    btn.setAttribute("aria-label", label);
    let resetTimer;
    btn.addEventListener("click", async () => {
      try {
        await copyText(readText());
        btn.textContent = "Copied!";
        btn.dataset.copied = "true";
      } catch (_err) {
        btn.textContent = "Failed";
        delete btn.dataset.copied;
      }
      clearTimeout(resetTimer);
      resetTimer = setTimeout(() => {
        btn.textContent = "Copy";
        delete btn.dataset.copied;
      }, 1500);
    });
    return btn;
  }

  function addDiagramTools(pre) {
    const wrap = pre.parentNode;
    if (!wrap.classList.contains("prelive-mermaid") || wrap.querySelector(".prelive-diagram-tools")) return;
    // Keep controls outside the pre so they never become part of the diagram text.
    const tools = document.createElement("div");
    tools.className = "prelive-diagram-tools";
    const toggle = document.createElement("button");
    toggle.type = "button";
    toggle.textContent = "Source";
    toggle.className = "prelive-source-toggle";
    toggle.onclick = () => {
      const show = wrap.dataset.showSource !== "true";
      wrap.dataset.showSource = String(show);
      toggle.textContent = show ? "Diagram" : "Source";
    };
    tools.appendChild(toggle);
    tools.appendChild(copyButton("Copy Mermaid source", () => pre.textContent));
    wrap.insertBefore(tools, pre);
  }

  function enhanceCodeBlocks() {
    for (const pre of container.querySelectorAll("pre")) {
      if (pre.classList.contains("mermaid")) {
        addDiagramTools(pre);
      } else if (!pre.querySelector(".prelive-copy-btn")) {
        const btn = copyButton("Copy code", () => pre.querySelector("code")?.textContent || "");
        btn.className = "prelive-copy-btn";
        pre.appendChild(btn);
      }
    }
  }

  enhanceCodeBlocks();
  renderMermaidBlocks();
  setStatus("reconnecting", "Connecting");
  connect();
})();
