(() => {
  "use strict";
  const script = document.currentScript;
  const dataset = script && script.dataset ? script.dataset : {};
  const dirId = dataset.dirId || "";
  let currentGen = dataset.gen || "0";
  const reloadMode = dataset.reloadMode === "morph" ? "morph" : "full";
  const morphSelector = dataset.morphSelector || "body";
  if (!dirId) return;

  let es = null;
  let retryDelay = 500;
  let retryTimerId = 0;
  let stopped = false;
  let isFetching = false;
  let pendingUpdate = false;
  let rafApplyId = 0;

  function closeES() {
    if (retryTimerId) { clearTimeout(retryTimerId); retryTimerId = 0; }
    if (es) { es.close(); es = null; }
  }

  function fallbackReload() {
    closeES();
    location.reload();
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

  function isStatefulFormEl(el) {
    return el.tagName === "INPUT" || el.tagName === "TEXTAREA" || el.tagName === "SELECT";
  }

  function sameFormIdentity(a, b) {
    return (a.getAttribute("id") || "") === (b.getAttribute("id") || "") &&
      (a.getAttribute("name") || "") === (b.getAttribute("name") || "") &&
      (a.getAttribute("type") || "") === (b.getAttribute("type") || "");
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
    if (isStatefulFormEl(oldNode) && !sameFormIdentity(oldNode, newNode)) {
      oldNode.replaceWith(newNode.cloneNode(true));
      return;
    }
    if (oldNode.isEqualNode(newNode)) return;

    const keepScroll = oldNode.tagName === "PRE" || oldNode.tagName === "TABLE";
    const prevScrollLeft = keepScroll ? oldNode.scrollLeft : 0;
    const prevScrollTop = keepScroll ? oldNode.scrollTop : 0;
    syncAttributes(oldNode, newNode);
    morphChildren(oldNode, newNode);
    if (keepScroll) {
      if (prevScrollLeft > 0) oldNode.scrollLeft = prevScrollLeft;
      if (prevScrollTop > 0) oldNode.scrollTop = prevScrollTop;
    }
  }

  function morphChildren(oldParent, newParent) {
    const oldNodes = Array.from(oldParent.childNodes);
    const newNodes = Array.from(newParent.childNodes);
    const oldById = new Map();
    for (let i = 0; i < oldNodes.length; i++) {
      const n = oldNodes[i];
      if (n.nodeType === Node.ELEMENT_NODE) {
        const id = n.getAttribute("id");
        if (id && !oldById.has(id)) oldById.set(id, n);
      }
    }

    const used = new Set();
    let oldIdx = 0;
    for (let i = 0; i < newNodes.length; i++) {
      const nextNode = newNodes[i];
      let matched = null;
      if (nextNode.nodeType === Node.ELEMENT_NODE) {
        const id = nextNode.getAttribute("id");
        if (id && oldById.has(id)) {
          const keyed = oldById.get(id);
          if (!used.has(keyed)) matched = keyed;
        }
      }
      if (!matched) {
        while (oldIdx < oldNodes.length && used.has(oldNodes[oldIdx])) oldIdx++;
        if (oldIdx < oldNodes.length) {
          const cand = oldNodes[oldIdx];
          const candId = cand.nodeType === Node.ELEMENT_NODE ? cand.getAttribute("id") : null;
          const nextId = nextNode.nodeType === Node.ELEMENT_NODE ? nextNode.getAttribute("id") : null;
          if (!candId || candId === nextId) {
            matched = cand;
            oldIdx++;
          }
        }
      }

      const refNode = oldParent.childNodes[i] || null;
      if (matched) {
        used.add(matched);
        if (matched !== refNode) oldParent.insertBefore(matched, refNode);
        morphNode(matched, nextNode);
      } else {
        oldParent.insertBefore(nextNode.cloneNode(true), refNode);
      }
    }

    for (let i = 0; i < oldNodes.length; i++) {
      if (!used.has(oldNodes[i]) && oldNodes[i].parentNode === oldParent) {
        oldNodes[i].remove();
      }
    }
  }

  function scrollToAnchor(anchor) {
    if (typeof anchor !== "string" || !anchor) return;
    const id = anchor.charAt(0) === "#" ? anchor.slice(1) : anchor;
    if (!id) return;
    const el = document.getElementById(id);
    if (el && typeof el.scrollIntoView === "function") {
      el.scrollIntoView({ behavior: "smooth", block: "center" });
    }
  }

  function headAssetSig(d) {
    if (!d || !d.head) return "";
    const parts = [];
    const nodes = d.head.querySelectorAll('link[rel~="stylesheet"], script, style');
    for (let i = 0; i < nodes.length; i++) {
      const el = nodes[i];
      if (el.tagName === "STYLE") {
        parts.push("S:" + (el.getAttribute("media") || "") + ":" + (el.textContent || ""));
      } else if (el.tagName === "LINK") {
        parts.push(
          "L:" +
            (el.getAttribute("href") || "") +
            "|" +
            (el.getAttribute("media") || "") +
            "|" +
            (el.getAttribute("integrity") || "")
        );
      } else if (el.hasAttribute("src")) {
        parts.push(
          "J:" +
            (el.getAttribute("src") || "") +
            "|" +
            (el.getAttribute("type") || "") +
            "|" +
            (el.getAttribute("integrity") || "")
        );
      } else {
        parts.push("I:" + (el.getAttribute("type") || "") + ":" + (el.textContent || ""));
      }
    }
    return parts.join("\n");
  }

  async function fetchAndMorph() {
    if (isFetching) { pendingUpdate = true; return; }
    isFetching = true;
    pendingUpdate = false;

    try {
      const res = await fetch(location.href, {
        method: "GET",
        cache: "no-store",
        headers: { Accept: "text/html" },
      });
      if (!res.ok) {
        fallbackReload();
        return;
      }
      const html = await res.text();
      const doc = new DOMParser().parseFromString(html, "text/html");
      // Limitation: content edits to external CSS/JS files with unchanged URLs are not
      // detected in morph mode; use reload_mode = "full" when editing external CSS/JS.
      if (headAssetSig(document) !== headAssetSig(doc)) {
        fallbackReload();
        return;
      }
      const currentTarget = document.querySelector(morphSelector);
      const nextTarget = doc.querySelector(morphSelector);
      if (!currentTarget || !nextTarget) {
        fallbackReload();
        return;
      }

      const nextScript = doc.querySelector('script[src="/__prelive/reload.js"]');
      const nextGen = nextScript && nextScript.dataset && nextScript.dataset.gen ? nextScript.dataset.gen : null;

      const applyMorph = () => {
        rafApplyId = 0;
        const prevWindowX = window.scrollX;
        const prevWindowY = window.scrollY;
        const prevTargetX = currentTarget.scrollLeft;
        const prevTargetY = currentTarget.scrollTop;

        if (doc.title && doc.title !== document.title) {
          document.title = doc.title;
        }
        syncAttributes(currentTarget, nextTarget);
        morphChildren(currentTarget, nextTarget);
        if (nextGen) currentGen = nextGen;

        currentTarget.scrollLeft = prevTargetX;
        currentTarget.scrollTop = prevTargetY;
        window.scrollTo(prevWindowX, prevWindowY);
      };

      if (typeof requestAnimationFrame === "function") {
        if (rafApplyId) cancelAnimationFrame(rafApplyId);
        rafApplyId = requestAnimationFrame(applyMorph);
      } else {
        applyMorph();
      }
    } catch (_err) {
      fallbackReload();
      return;
    } finally {
      isFetching = false;
      if (pendingUpdate) fetchAndMorph();
    }
  }

  function handleNavigate(ev) {
    try {
      const payload = JSON.parse(ev.data || "{}");
      if (!payload || typeof payload.path !== "string") return;
      const base = `/static/${encodeURIComponent(dirId)}/`;
      const normPath = payload.path.replace(/^\/+/, "");
      if (normPath.includes("\\") || normPath.split("/").includes("..")) return;
      const anchor = typeof payload.anchor === "string" ? payload.anchor.replace(/^#/, "") : "";
      const curRel = location.pathname.startsWith(base) ? location.pathname.slice(base.length) : null;
      let samePath = curRel === normPath;
      if (!samePath && curRel !== null) {
        try {
          samePath = decodeURIComponent(curRel) === decodeURIComponent(normPath);
        } catch (_decodeErr) {}
      }
      if (samePath) {
        if (anchor) scrollToAnchor(anchor);
        return;
      }
      const targetUrl = new URL(base + normPath + (anchor ? "#" + anchor : ""), location.origin);
      if (targetUrl.origin !== location.origin || !targetUrl.pathname.startsWith(base)) return;
      closeES();
      location.replace(targetUrl.pathname + targetUrl.search + targetUrl.hash);
    } catch (_err) {}
  }

  function handleAnchor(ev) {
    try {
      const payload = JSON.parse(ev.data || "{}");
      if (payload && typeof payload.anchor === "string") {
        scrollToAnchor(payload.anchor);
      }
    } catch (_err) {}
  }

  function connect() {
    if (stopped || document.hidden) return;
    closeES();
    es = new EventSource(`/events/${encodeURIComponent(dirId)}?gen=${encodeURIComponent(currentGen)}`);
    es.addEventListener("open", () => { retryDelay = 500; });
    es.addEventListener("reload", (ev) => {
      const nextGen = (ev && (ev.lastEventId || ev.data)) || "";
      if (nextGen) currentGen = String(nextGen);
      if (reloadMode === "morph") {
        fetchAndMorph();
      } else {
        fallbackReload();
      }
    });
    es.addEventListener("navigate", handleNavigate);
    es.addEventListener("anchor", handleAnchor);
    es.addEventListener("shutdown", () => {
      stopped = true;
      closeES();
    });
    es.addEventListener("error", () => {
      closeES();
      if (!stopped && !document.hidden) {
        const d = retryDelay;
        retryDelay = Math.min(15000, retryDelay * 2);
        retryTimerId = setTimeout(() => { retryTimerId = 0; connect(); }, d);
      }
    });
  }

  window.addEventListener("pagehide", closeES);
  window.addEventListener("pageshow", (ev) => {
    if (ev && ev.persisted && !stopped) {
      retryDelay = 500;
      connect();
    }
  });
  document.addEventListener("visibilitychange", () => {
    if (document.hidden) {
      closeES();
    } else if (!stopped && !es) {
      retryDelay = 500;
      connect();
    }
  });
  connect();
})();
