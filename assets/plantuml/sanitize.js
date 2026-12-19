const DISALLOWED_SVG_TAGS = new Set([
  "script",
  "foreignobject",
  "iframe",
  "object",
  "embed",
  "applet",
  "meta",
  "base",
]);

function isUnsafeUri(value) {
  const cleaned = String(value || "").replace(/[\u0000-\u0020]+/g, "").toLowerCase();
  if (!cleaned) return false;
  if (cleaned.startsWith("javascript:") || cleaned.startsWith("vbscript:")) return true;
  if (cleaned.startsWith("data:") && !/^data:image\/(png|jpeg|jpg|gif|webp);base64,/i.test(cleaned)) {
    return true;
  }
  return false;
}

function sanitizeSvg(svgText) {
  if (typeof svgText !== "string" || !svgText.trim()) return null;
  const parser = new DOMParser();
  const parsed = parser.parseFromString(svgText, "image/svg+xml");
  if (!parsed || parsed.querySelector("parsererror")) return null;
  const svg = parsed.documentElement;
  if (!svg || String(svg.tagName || "").toLowerCase() !== "svg") return null;

  const walk = (node) => {
    const children = Array.from(node.childNodes || []);
    for (const child of children) {
      if (child.nodeType === 1) {
        const tag = String(child.tagName || "").toLowerCase();
        if (DISALLOWED_SVG_TAGS.has(tag)) {
          child.remove();
          continue;
        }
        const attrs = Array.from(child.attributes || []);
        for (const attr of attrs) {
          const name = String(attr.name || "").toLowerCase();
          if (name.startsWith("on")) {
            child.removeAttribute(attr.name);
            continue;
          }
          if (name === "href" || name === "xlink:href" || name === "src" || name === "action") {
            if (isUnsafeUri(attr.value)) {
              child.removeAttribute(attr.name);
            }
          }
        }
        walk(child);
      }
    }
  };

  for (const attr of Array.from(svg.attributes || [])) {
    const name = String(attr.name || "").toLowerCase();
    if (name.startsWith("on")) {
      svg.removeAttribute(attr.name);
    }
  }
  walk(svg);
  return svg;
}
