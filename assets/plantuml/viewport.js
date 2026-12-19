function createCanvasViewport(viewport, canvas, controls, baseTitle) {
  const { zoomOutBtn, zoomResetBtn, zoomInBtn, fitBtn, saveSvgBtn, savePngBtn } = controls;
  const shadow = typeof canvas.attachShadow === "function" ? canvas.attachShadow({ mode: "open" }) : canvas;
  let currentSvg = null;
  let natWidth = 0;
  let natHeight = 0;
  let scale = 1;
  let hasInitialScale = false;

  function isValidSize(v) {
    return Number.isFinite(v) && v > 0;
  }

  function measureSvg(svg) {
    const vb = svg.viewBox && svg.viewBox.baseVal;
    if (vb && isValidSize(vb.width) && isValidSize(vb.height)) {
      return { width: vb.width, height: vb.height };
    }
    const wAttr = parseFloat(svg.getAttribute("width"));
    const hAttr = parseFloat(svg.getAttribute("height"));
    if (isValidSize(wAttr) && isValidSize(hAttr)) {
      return { width: wAttr, height: hAttr };
    }
    if (typeof svg.getBoundingClientRect === "function") {
      const rect = svg.getBoundingClientRect();
      if (isValidSize(rect.width) && isValidSize(rect.height)) {
        return { width: rect.width, height: rect.height };
      }
    }
    return { width: 400, height: 300 };
  }

  function applyScale(next, x, y) {
    if (!currentSvg || !isValidSize(natWidth) || !isValidSize(natHeight)) return;
    const ratio = Math.min(8, Math.max(0.05, next));
    const cx = x !== undefined ? x : (viewport.clientWidth || 0) / 2;
    const cy = y !== undefined ? y : (viewport.clientHeight || 0) / 2;
    const left = (viewport.scrollLeft + cx - Math.max(0, ((viewport.clientWidth || 0) - natWidth * scale) / 2)) / scale;
    const top = (viewport.scrollTop + cy - Math.max(0, ((viewport.clientHeight || 0) - natHeight * scale) / 2)) / scale;
    scale = ratio;
    currentSvg.style.width = `${natWidth * scale}px`;
    currentSvg.style.height = `${natHeight * scale}px`;
    viewport.scrollLeft = left * scale - cx;
    viewport.scrollTop = top * scale - cy;
    if (zoomResetBtn) zoomResetBtn.textContent = `${Math.round(scale * 100)}%`;
  }

  function fitToViewport() {
    if (!currentSvg || !isValidSize(natWidth) || !isValidSize(natHeight)) return;
    const vw = Math.max(1, (viewport.clientWidth || 0) - 48);
    const vh = Math.max(1, (viewport.clientHeight || 0) - 48);
    applyScale(Math.min(vw / natWidth, vh / natHeight, 1));
  }

  function setButtonsDisabled(disabled) {
    for (const btn of [zoomOutBtn, zoomResetBtn, zoomInBtn, fitBtn, saveSvgBtn, savePngBtn]) {
      if (btn) btn.disabled = disabled;
    }
  }

  function setSvg(svg) {
    const prevScrollLeft = viewport.scrollLeft;
    const prevScrollTop = viewport.scrollTop;
    const preservedScale = scale;

    const imported = typeof document.importNode === "function" ? document.importNode(svg, true) : svg.cloneNode(true);
    imported.style.maxWidth = "none";
    imported.style.display = "block";
    while (shadow.firstChild) shadow.firstChild.remove();
    shadow.appendChild(imported);
    currentSvg = imported;

    const dims = measureSvg(imported);
    natWidth = dims.width;
    natHeight = dims.height;
    setButtonsDisabled(false);

    if (!hasInitialScale) {
      hasInitialScale = true;
      fitToViewport();
    } else {
      scale = preservedScale;
      currentSvg.style.width = `${natWidth * scale}px`;
      currentSvg.style.height = `${natHeight * scale}px`;
      viewport.scrollLeft = prevScrollLeft;
      viewport.scrollTop = prevScrollTop;
      if (zoomResetBtn) zoomResetBtn.textContent = `${Math.round(scale * 100)}%`;
    }
  }

  function clear() {
    while (shadow.firstChild) shadow.firstChild.remove();
    currentSvg = null;
    natWidth = 0;
    natHeight = 0;
    hasInitialScale = false;
    setButtonsDisabled(true);
  }

  async function exportDiagram(format) {
    if (!currentSvg || !isValidSize(natWidth) || !isValidSize(natHeight)) return;
    const clone = currentSvg.cloneNode(true);
    clone.style.maxWidth = "none";
    clone.removeAttribute("style");
    clone.setAttribute("width", String(Math.ceil(natWidth)));
    clone.setAttribute("height", String(Math.ceil(natHeight)));
    const xml = new XMLSerializer().serializeToString(clone);
    let blob = new Blob([xml], { type: "image/svg+xml;charset=utf-8" });
    if (format === "png") {
      const image = new Image();
      image.src = "data:image/svg+xml;charset=utf-8," + encodeURIComponent(xml);
      await image.decode();
      const s = Math.min(2, 8192 / Math.max(natWidth, natHeight), Math.sqrt(16000000 / (natWidth * natHeight)));
      const out = document.createElement("canvas");
      out.width = Math.ceil(natWidth * s);
      out.height = Math.ceil(natHeight * s);
      const ctx = out.getContext("2d");
      ctx.fillStyle = getComputedStyle(document.documentElement).backgroundColor || "#ffffff";
      ctx.fillRect(0, 0, out.width, out.height);
      ctx.drawImage(image, 0, 0, out.width, out.height);
      blob = await new Promise((resolve) => out.toBlob(resolve, "image/png"));
      if (!blob) throw new Error("Could not encode the diagram as PNG");
    }
    const stem = String(baseTitle || "diagram").replace(/\.[^./\\]+$/, "") || "diagram";
    const link = document.createElement("a");
    link.href = URL.createObjectURL(blob);
    link.download = `${stem}.${format}`;
    link.click();
    setTimeout(() => URL.revokeObjectURL(link.href), 30000);
  }

  setButtonsDisabled(true);

  if (zoomOutBtn) zoomOutBtn.addEventListener("click", () => applyScale(scale / 1.25));
  if (zoomInBtn) zoomInBtn.addEventListener("click", () => applyScale(scale * 1.25));
  if (zoomResetBtn) zoomResetBtn.addEventListener("click", () => applyScale(1));
  if (fitBtn) fitBtn.addEventListener("click", () => fitToViewport());

  for (const [btn, fmt] of [[saveSvgBtn, "svg"], [savePngBtn, "png"]]) {
    if (!btn) continue;
    const label = btn.textContent;
    btn.addEventListener("click", async () => {
      btn.disabled = true;
      try {
        await exportDiagram(fmt);
      } catch (_err) {
        btn.textContent = "Failed";
        setTimeout(() => { btn.textContent = label; }, 2000);
      } finally {
        btn.disabled = !currentSvg;
      }
    });
  }

  viewport.addEventListener("wheel", (event) => {
    if (event.ctrlKey || !event.deltaY || !currentSvg) return;
    event.preventDefault();
    const rect = viewport.getBoundingClientRect();
    applyScale(scale * (event.deltaY < 0 ? 1.15 : 1 / 1.15), event.clientX - rect.left, event.clientY - rect.top);
  }, { passive: false });

  if (typeof viewport.addEventListener === "function") {
    viewport.addEventListener("pointerdown", (event) => {
      if (event.button !== 0 || event.pointerType === "touch" || !currentSvg) return;
      event.preventDefault();
      if (typeof viewport.setPointerCapture === "function") {
        viewport.setPointerCapture(event.pointerId);
      }
      const startX = viewport.scrollLeft + event.clientX;
      const startY = viewport.scrollTop + event.clientY;
      const onMove = (move) => {
        viewport.scrollLeft = startX - move.clientX;
        viewport.scrollTop = startY - move.clientY;
      };
      const onEnd = () => {
        viewport.removeEventListener("pointermove", onMove);
        viewport.removeEventListener("lostpointercapture", onEnd);
        viewport.removeEventListener("pointerup", onEnd);
      };
      viewport.addEventListener("pointermove", onMove);
      viewport.addEventListener("lostpointercapture", onEnd);
      viewport.addEventListener("pointerup", onEnd);
    });
  }

  return {
    setSvg,
    clear,
    fit: fitToViewport,
    zoom: applyScale,
    hasSvg: () => currentSvg !== null,
  };
}
