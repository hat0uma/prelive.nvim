function startEvents(root, container, config, scroll, viewer, refresh) {
  const { captureScrollAnchor, restoreScrollAnchor, scheduleCursorSync } = scroll;
  const morphChildren = createMorpher();
  const statusEl = document.getElementById("prelive-status");
  const statusTextEl = document.getElementById("prelive-status-text");
  let lastEtag = root.dataset.etag || "";
  let currentGen = (() => {
    const m = config.eventsUrl.match(/[?&]gen=([^&]+)/);
    return m ? decodeURIComponent(m[1]) : null;
  })();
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

  let isFetching = false;
  let pendingUpdate = false;
  let rafApplyId = 0;

  function markMissing() {
    if (rafApplyId) cancelAnimationFrame(rafApplyId);
    rafApplyId = 0;
    if (missingNotice) return;
    viewer.close();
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
        scroll.invalidate();
        viewer.closeStaleViewer();
        if (nextEtag) lastEtag = nextEtag;
        refresh();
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

  setStatus("reconnecting", "Connecting");
  connect();
}
