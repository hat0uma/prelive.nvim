function createViewer() {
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
      if (!blob) throw new Error("Could not encode the diagram as PNG");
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
    const valid = size => Number.isFinite(size) && size > 0;
    let bounds = original.viewBox?.baseVal;
    if (!valid(bounds?.width) || !valid(bounds?.height)) bounds = original.getBoundingClientRect();
    const { width, height } = bounds;
    if (!valid(width) || !valid(height)) return;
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

  return { openDiagram, closeStaleViewer, close: () => diagramViewer?.dialog.close() };
}
