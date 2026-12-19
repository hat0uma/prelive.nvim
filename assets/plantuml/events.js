function startPlantumlEvents(root, config, ui, callbacks) {
  const statusEl = document.getElementById("prelive-status");
  const statusTextEl = document.getElementById("prelive-status-text");
  let lastEtag = root.dataset.etag || "";
  let currentGen = (() => {
    const m = config.eventsUrl.match(/[?&]gen=([^&]+)/);
    return m ? decodeURIComponent(m[1]) : null;
  })();
  let missing = false;
  let missingRetry = 0;

  function setStatus(state, label) {
    if (!statusEl || !statusTextEl) return;
    if (missing && state === "connected") {
      state = "missing";
      label = "File missing";
    }
    statusEl.dataset.state = state;
    statusTextEl.textContent = label;
  }

  function markMissing() {
    if (missing) return;
    missing = true;
    ui.showMissing();
    if (statusEl?.dataset.state === "connected") setStatus("connected", "Live");
  }

  function clearMissing() {
    if (!missing) return;
    missing = false;
    ui.hideMissing();
    if (statusEl?.dataset.state === "missing") setStatus("connected", "Live");
  }

  let isFetching = false;
  let pendingUpdate = false;

  async function fetchAndUpdate() {
    if (!config.sourceUrl) return;
    if (isFetching) { pendingUpdate = true; return; }
    clearTimeout(missingRetry);
    isFetching = true;
    pendingUpdate = false;

    try {
      const headers = { Accept: "text/plain" };
      if (lastEtag) headers["If-None-Match"] = lastEtag;
      const res = await fetch(config.sourceUrl, { method: "GET", cache: "no-store", headers });
      if (res.status === 404) {
        markMissing();
        return;
      }
      if (res.status === 304) {
        clearMissing();
        callbacks.onUnchangedSource();
        return;
      }
      if (!res.ok) return;
      const getHeader = (name) => (res.headers && typeof res.headers.get === "function" ? res.headers.get(name) : null);
      if (getHeader("X-Prelive-Plantuml-Raw") !== "1") {
        if (typeof location !== "undefined" && typeof location.reload === "function") {
          location.reload();
        }
        return;
      }
      const nextEtag = getHeader("ETag");
      const text = await res.text();
      clearMissing();
      if (nextEtag) lastEtag = nextEtag;
      callbacks.onSource(text);
    } catch (_err) {
      // Non-fatal; next event or reconnect will recover.
    } finally {
      isFetching = false;
      if (pendingUpdate) {
        fetchAndUpdate();
      } else if (missing && !shutdown && !document.hidden) {
        missingRetry = setTimeout(() => {
          if (missing && !shutdown && !document.hidden) fetchAndUpdate();
        }, 5000);
      }
    }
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
      if (wasReconnect) fetchAndUpdate();
    });

    es.addEventListener("reload", (ev) => {
      const nextGen = (ev && (ev.lastEventId || ev.data)) || "";
      if (nextGen) currentGen = String(nextGen);
      fetchAndUpdate();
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
      fetchAndUpdate();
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
      fetchAndUpdate();
    }
  });

  setStatus("reconnecting", "Connecting");
  connect();
}
