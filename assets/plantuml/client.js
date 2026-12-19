const root = document.getElementById("prelive-plantuml-root");
const viewportEl = document.getElementById("puml-viewport");
const canvasEl = document.getElementById("puml-canvas");
const sourcePre = document.getElementById("puml-source");
const sourcePane = document.getElementById("puml-source-pane");
const errorEl = document.getElementById("puml-error");
const missingEl = document.getElementById("puml-missing");
const loadingEl = document.getElementById("puml-loading");
const themeBtn = document.getElementById("prelive-theme-toggle");
const sourceToggleBtn = document.getElementById("puml-source-toggle");
const copyBtn = document.getElementById("puml-copy");

if (!root || !viewportEl || !canvasEl || !sourcePre) return;

const maxSvgParsed = Number(root.dataset.maxSvgSize);
const config = {
  eventsUrl: root.dataset.eventsUrl || "",
  sourceUrl: root.dataset.sourceUrl || "",
  svgUrl: root.dataset.svgUrl || "",
  backend: root.dataset.backend || "js",
  jsBase: root.dataset.jsBase || "/__prelive/plantuml/",
  plantumlIntegrity: root.dataset.plantumlIntegrity || "",
  vizIntegrity: root.dataset.vizIntegrity || "",
  themesIntegrity: root.dataset.themesIntegrity || "",
  openIconicIntegrity: root.dataset.openiconicIntegrity || "",
  stdlibBase: root.dataset.stdlibBase || "",
  allowLocalInclude: root.dataset.allowLocalInclude !== "false",
  maxSvgSize: Number.isFinite(maxSvgParsed) ? maxSvgParsed : 8192,
  docPath: root.dataset.docPath || "",
  servePrefix: root.dataset.servePrefix || "",
  title: root.dataset.title || "diagram",
  importModule: typeof globalThis.__prelivePlantumlImport === "function"
    ? globalThis.__prelivePlantumlImport
    : undefined,
};

let currentSource = sourcePre.textContent || "";
let showingSource = false;

const ui = {
  showLoading() {
    if (loadingEl) loadingEl.hidden = false;
  },
  hideLoading() {
    if (loadingEl) loadingEl.hidden = true;
  },
  showError(message) {
    if (!errorEl) return;
    errorEl.textContent = message;
    errorEl.hidden = false;
  },
  clearError() {
    if (!errorEl) return;
    errorEl.textContent = "";
    errorEl.hidden = true;
  },
  showMissing() {
    if (missingEl) missingEl.hidden = false;
    viewportEl.hidden = true;
    if (sourcePane) sourcePane.hidden = true;
    ui.hideLoading();
    ui.clearError();
  },
  hideMissing() {
    if (missingEl) missingEl.hidden = true;
    viewportEl.hidden = showingSource;
    if (sourcePane) sourcePane.hidden = !showingSource;
  },
};

const darkSchemeQuery = window.matchMedia("(prefers-color-scheme: dark)");
const viewport = createCanvasViewport(
  viewportEl,
  canvasEl,
  {
    zoomOutBtn: document.getElementById("puml-zoom-out"),
    zoomResetBtn: document.getElementById("puml-zoom-reset"),
    zoomInBtn: document.getElementById("puml-zoom-in"),
    fitBtn: document.getElementById("puml-fit"),
    saveSvgBtn: document.getElementById("puml-save-svg"),
    savePngBtn: document.getElementById("puml-save-png"),
  },
  config.title
);
const loader = createRuntimeLoader(config);
let renderer = null;
const theme = setupPlantumlTheme(themeBtn, darkSchemeQuery, () => {
  if (renderer) renderer.render(currentSource, { force: true });
});
renderer = createPlantumlRenderer(config, theme, viewport, loader, ui);

if (sourceToggleBtn && sourcePane) {
  sourceToggleBtn.addEventListener("click", () => {
    showingSource = !showingSource;
    sourceToggleBtn.setAttribute("aria-pressed", showingSource ? "true" : "false");
    sourceToggleBtn.textContent = showingSource ? "Diagram" : "Source";
    if (!missingEl || missingEl.hidden) {
      viewportEl.hidden = showingSource;
      sourcePane.hidden = !showingSource;
    }
  });
}

if (copyBtn) {
  const defaultLabel = copyBtn.textContent;
  copyBtn.addEventListener("click", async () => {
    try {
      await navigator.clipboard.writeText(currentSource);
      copyBtn.textContent = "Copied!";
    } catch (_err) {
      copyBtn.textContent = "Failed";
    }
    setTimeout(() => { copyBtn.textContent = defaultLabel; }, 1500);
  });
}

renderer.render(currentSource);

startPlantumlEvents(root, config, ui, {
  onSource(nextSource) {
    currentSource = nextSource;
    sourcePre.textContent = nextSource;
    renderer.render(currentSource);
  },
  onUnchangedSource() {
    // Re-render when an included local file may have changed, or for server backends.
    if (config.backend !== "js" || /^\s*!(include|includesub|theme)\b/im.test(currentSource)) {
      renderer.render(currentSource, { force: true });
    }
  },
});
