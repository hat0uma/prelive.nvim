const root = document.getElementById("prelive-root");
const container = document.getElementById("markdown-body");
const themeBtn = document.getElementById("prelive-theme-toggle");
if (!root || !container) return;

const config = {
  eventsUrl: root.dataset.eventsUrl || "",
  fragmentUrl: root.dataset.fragmentUrl || "",
  syncScroll: root.dataset.syncScroll !== "false",
  mermaidSrc: root.dataset.mermaidSrc || "",
  docPath: root.dataset.docPath || "",
};

const darkSchemeQuery = window.matchMedia("(prefers-color-scheme: dark)");
const viewer = createViewer();
const render = createDiagramRenderer(root, container, config, darkSchemeQuery, viewer);
const enhance = createCodeEnhancer(container);
function refresh() {
  enhance();
  render();
}
setupTheme(themeBtn, darkSchemeQuery, render);
refresh();
startEvents(root, container, config, createScrollSync(container, config), viewer, refresh);
