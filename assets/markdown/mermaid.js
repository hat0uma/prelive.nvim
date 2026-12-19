function createDiagramRenderer(root, container, config, darkSchemeQuery, viewer) {
  const { openDiagram, closeStaleViewer } = viewer;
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
      if (root.dataset.mermaidIntegrity) script.integrity = root.dataset.mermaidIntegrity;
      script.referrerPolicy = "no-referrer";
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

      let lastYield = Date.now();
      for (let i = 0; i < currentBlocks.length; i++) {
        if (pendingMermaidRender) break;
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

        // Rendering many diagrams in one microtask chain can starve SSE and paints.
        if (Date.now() - lastYield >= 16) {
          await new Promise(resolve => setTimeout(resolve, 0));
          lastYield = Date.now();
          if (pendingMermaidRender) break;
        }
        if (!wrap.isConnected) continue;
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

  return renderMermaidBlocks;
}
