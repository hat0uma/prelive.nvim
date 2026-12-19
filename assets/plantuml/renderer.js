function createPlantumlRenderer(config, theme, viewport, loader, ui) {
  let renderSeq = 0;
  let lastRenderKey = null;

  async function renderViaJs(source, dark, seq) {
    const engine = await loader.ensureEngine();
    if (seq !== renderSeq) return;
    await loader.ensureOptionalAssets(source);
    if (seq !== renderSeq) return;

    const lines = source.replace(/\r\n/g, "\n").split("\n");
    const svgText = await new Promise((resolve, reject) => {
      try {
        engine.renderToString(
          lines,
          (svg) => resolve(svg),
          (message) => reject(new Error(message || "PlantUML rendering error")),
          { dark, maxSvgSize: config.maxSvgSize }
        );
      } catch (err) {
        reject(err);
      }
    });
    if (seq !== renderSeq) return;

    const svgEl = sanitizeSvg(svgText);
    if (!svgEl) {
      throw new Error("PlantUML returned an invalid SVG payload.");
    }
    ui.hideLoading();
    ui.clearError();
    viewport.setSvg(svgEl);
  }

  async function renderViaServer(dark, seq) {
    const sep = config.svgUrl.includes("?") ? "&" : "?";
    const url = `${config.svgUrl}${sep}dark=${dark ? "1" : "0"}`;
    const res = await fetch(url, { method: "GET", cache: "no-store", headers: { Accept: "image/svg+xml" } });
    if (seq !== renderSeq) return;
    const text = await res.text();
    if (seq !== renderSeq) return;
    if (!res.ok) {
      throw new Error(text.trim() || `PlantUML server rendering failed (HTTP ${res.status})`);
    }
    const svgEl = sanitizeSvg(text);
    if (!svgEl) {
      throw new Error("Backend returned an invalid SVG payload.");
    }
    ui.hideLoading();
    ui.clearError();
    viewport.setSvg(svgEl);
  }

  async function render(source, opts = {}) {
    const dark = theme.isDark();
    const text = typeof source === "string" ? source : "";
    const key = `${config.backend}:${dark ? "dark" : "light"}:${text}`;
    if (!opts.force && key === lastRenderKey && viewport.hasSvg()) {
      return;
    }

    const seq = ++renderSeq;

    if (config.backend === "js" && !text.trim()) {
      lastRenderKey = key;
      ui.hideLoading();
      ui.clearError();
      viewport.clear();
      return;
    }

    if (!viewport.hasSvg()) {
      ui.showLoading();
    }

    try {
      if (config.backend === "js") {
        await renderViaJs(text, dark, seq);
      } else {
        await renderViaServer(dark, seq);
      }
      if (seq === renderSeq) {
        lastRenderKey = key;
      }
    } catch (err) {
      if (seq !== renderSeq) return;
      ui.hideLoading();
      // Preserve the previous valid diagram on transient syntax errors while editing.
      ui.showError(err && err.message ? err.message : String(err));
    }
  }

  return { render };
}
