import assert from "node:assert/strict";
import { createHash } from "node:crypto";
import fs from "node:fs";
import path from "node:path";
import vm from "node:vm";

const asset = (file) => fs.readFileSync(path.resolve("assets/plantuml", file), "utf8");
const provenance = asset("vendor/PLANTUML_PROVENANCE.md");
const templateLua = fs.readFileSync(path.resolve("lua/prelive/plantuml/template.lua"), "utf8");

// 1. Verify bundled @plantuml/core SHA-256 digests match provenance and SRI hashes
for (const file of ["plantuml.js", "viz-global.js", "themes.js", "openiconic.js"]) {
  const bytes = fs.readFileSync(path.resolve("assets/plantuml/vendor", file));
  const digest = createHash("sha256").update(bytes).digest();
  assert.ok(provenance.includes(digest.toString("hex")), `${file} digest differs from PLANTUML_PROVENANCE.md`);
  assert.ok(
    templateLua.includes(`"sha256-${digest.toString("base64")}"`),
    `${file} SRI digest differs from lua/prelive/plantuml/template.lua`
  );
}

const clientJsCode = [
  '(() => { "use strict";',
  ...asset("client.list").trim().split(/\s+/).map(asset),
  "})();",
].join("\n");

function createMockBrowser({
  initialSource = "@startuml\nAlice -> Bob: Hi\n@enduml",
  backend = "js",
  docPath = "diagrams/arch.pu",
  servePrefix = "/static/1/",
  allowLocalInclude = true,
  files = {},
} = {}) {
  const listeners = new Map();
  let nextSeq = 1;

  class MockNode {
    constructor(nodeType) {
      this.nodeType = nodeType;
      this.parentNode = null;
      this.childNodes = [];
    }
    get firstChild() {
      return this.childNodes[0] || null;
    }
    appendChild(child) {
      if (child.parentNode) child.remove();
      child.parentNode = this;
      this.childNodes.push(child);
      return child;
    }
    remove() {
      if (!this.parentNode) return;
      const idx = this.parentNode.childNodes.indexOf(this);
      if (idx !== -1) this.parentNode.childNodes.splice(idx, 1);
      this.parentNode = null;
    }
    cloneNode(deep) {
      if (this.nodeType === 3) return new MockText(this.nodeValue);
      const clone = new MockElement(this.tagName);
      for (const [k, v] of this._attrs) clone.setAttribute(k, v);
      if (deep) {
        for (const c of this.childNodes) clone.appendChild(c.cloneNode(true));
      }
      return clone;
    }
  }

  class MockText extends MockNode {
    constructor(val) {
      super(3);
      this.nodeValue = String(val);
    }
    get textContent() { return this.nodeValue; }
    set textContent(v) { this.nodeValue = String(v); }
  }

  class MockElement extends MockNode {
    constructor(tagName) {
      super(1);
      this.tagName = tagName;
      this._attrs = new Map();
      this._listeners = new Map();
      this.style = {};
      this.hidden = false;
      this.disabled = false;
      this.scrollLeft = 0;
      this.scrollTop = 0;
      this.clientWidth = 800;
      this.clientHeight = 600;
      this.dataset = new Proxy({}, {
        get: (_, prop) => {
          const attr = "data-" + String(prop).replace(/[A-Z]/g, (m) => "-" + m.toLowerCase());
          return this._attrs.get(attr);
        },
        set: (_, prop, val) => {
          const attr = "data-" + String(prop).replace(/[A-Z]/g, (m) => "-" + m.toLowerCase());
          this.setAttribute(attr, String(val));
          return true;
        },
        deleteProperty: (_, prop) => {
          const attr = "data-" + String(prop).replace(/[A-Z]/g, (m) => "-" + m.toLowerCase());
          this.removeAttribute(attr);
          return true;
        },
      });
    }
    get attributes() {
      return Array.from(this._attrs.entries()).map(([name, value]) => ({ name, value }));
    }
    get src() { return this.getAttribute("src") || ""; }
    set src(val) { this.setAttribute("src", val); }
    setAttribute(name, val) { this._attrs.set(name, String(val)); }
    getAttribute(name) { return this._attrs.has(name) ? this._attrs.get(name) : null; }
    removeAttribute(name) { this._attrs.delete(name); }
    get textContent() { return this.childNodes.map((c) => c.textContent).join(""); }
    set textContent(v) {
      this.childNodes = [];
      if (v !== "") this.appendChild(new MockText(String(v)));
    }
    addEventListener(type, fn) {
      if (!this._listeners.has(type)) this._listeners.set(type, []);
      this._listeners.get(type).push(fn);
    }
    removeEventListener(type, fn) {
      const list = this._listeners.get(type);
      if (!list) return;
      const idx = list.indexOf(fn);
      if (idx !== -1) list.splice(idx, 1);
    }
    dispatchEvent(type, ev = {}) {
      for (const fn of this._listeners.get(type) || []) fn(ev);
    }
    querySelector(sel) {
      return this.querySelectorAll(sel)[0] || null;
    }
    querySelectorAll(sel) {
      const out = [];
      const target = sel.toLowerCase();
      const walk = (n) => {
        for (const c of n.childNodes) {
          if (c.nodeType === 1) {
            if (c.tagName.toLowerCase() === target) out.push(c);
            walk(c);
          }
        }
      };
      walk(this);
      return out;
    }
  }

  function parseXml(xml) {
    const root = new MockElement("root");
    const stack = [root];
    const re = /<(\/?)([a-zA-Z0-9:_-]+)([^>]*)>|([^<]+)/g;
    let m;
    while ((m = re.exec(xml)) !== null) {
      if (m[4] !== undefined) {
        stack[stack.length - 1].appendChild(new MockText(m[4]));
      } else if (m[1] === "/") {
        if (stack.length > 1) stack.pop();
      } else {
        const el = new MockElement(m[2]);
        const attrRe = /([a-zA-Z0-9:_-]+)(?:="([^"]*)")?/g;
        let am;
        while ((am = attrRe.exec(m[3])) !== null) {
          el.setAttribute(am[1], am[2] ?? "");
        }
        stack[stack.length - 1].appendChild(el);
        if (!m[3].trim().endsWith("/")) stack.push(el);
      }
    }
    return {
      documentElement: root.childNodes.find((c) => c.nodeType === 1) || null,
      querySelector: (sel) => root.querySelector(sel),
    };
  }

  const els = {
    root: new MockElement("body"),
    viewport: new MockElement("div"),
    canvas: new MockElement("div"),
    sourcePre: new MockElement("pre"),
    sourcePane: new MockElement("section"),
    errorEl: new MockElement("div"),
    missingEl: new MockElement("div"),
    loadingEl: new MockElement("div"),
    themeBtn: new MockElement("button"),
    statusEl: new MockElement("div"),
    statusTextEl: new MockElement("span"),
    sourceToggleBtn: new MockElement("button"),
    copyBtn: new MockElement("button"),
    zoomOutBtn: new MockElement("button"),
    zoomResetBtn: new MockElement("button"),
    zoomInBtn: new MockElement("button"),
    fitBtn: new MockElement("button"),
    saveSvgBtn: new MockElement("button"),
    savePngBtn: new MockElement("button"),
  };
  els.errorEl.hidden = true;
  els.missingEl.hidden = true;
  els.sourcePane.hidden = true;
  els.sourcePre.textContent = initialSource;
  els.sourceToggleBtn.textContent = "Source";
  els.copyBtn.textContent = "Copy";

  els.root.setAttribute("data-events-url", "/events/1?gen=0");
  els.root.setAttribute("data-source-url", `${servePrefix}${docPath}?raw=1`);
  els.root.setAttribute("data-svg-url", `${servePrefix}${docPath}?render=svg`);
  els.root.setAttribute("data-etag", '"init-etag"');
  els.root.setAttribute("data-backend", backend);
  els.root.setAttribute("data-js-base", "/__prelive/plantuml/");
  els.root.setAttribute("data-allow-local-include", allowLocalInclude ? "true" : "false");
  els.root.setAttribute("data-max-svg-size", "8192");
  els.root.setAttribute("data-doc-path", docPath);
  els.root.setAttribute("data-serve-prefix", servePrefix);
  els.root.setAttribute("data-title", "arch.pu");

  const idMap = {
    "prelive-plantuml-root": els.root,
    "puml-viewport": els.viewport,
    "puml-canvas": els.canvas,
    "puml-source": els.sourcePre,
    "puml-source-pane": els.sourcePane,
    "puml-error": els.errorEl,
    "puml-missing": els.missingEl,
    "puml-loading": els.loadingEl,
    "prelive-theme-toggle": els.themeBtn,
    "prelive-status": els.statusEl,
    "prelive-status-text": els.statusTextEl,
    "puml-source-toggle": els.sourceToggleBtn,
    "puml-copy": els.copyBtn,
    "puml-zoom-out": els.zoomOutBtn,
    "puml-zoom-reset": els.zoomResetBtn,
    "puml-zoom-in": els.zoomInBtn,
    "puml-fit": els.fitBtn,
    "puml-save-svg": els.saveSvgBtn,
    "puml-save-png": els.savePngBtn,
  };

  const head = new MockElement("head");
  const loadedScripts = [];
  const origAppend = head.appendChild.bind(head);
  head.appendChild = (el) => {
    origAppend(el);
    if (el.tagName.toLowerCase() === "script") {
      const src = el.getAttribute("src");
      loadedScripts.push(src);
      queueMicrotask(() => {
        if (src.endsWith("viz-global.js")) context.Viz = { instance: () => ({}) };
        if (src.endsWith("themes.js")) context.PLANTUML_THEMES = { cerulean: "" };
        if (src.endsWith("openiconic.js")) context.PLANTUML_OPENICONIC = { bell: "" };
        el.dispatchEvent("load");
      });
    }
    return el;
  };

  const doc = {
    documentElement: new MockElement("html"),
    head,
    body: els.root,
    hidden: false,
    createElement: (tag) => new MockElement(tag),
    getElementById: (id) => idMap[id] || null,
    addEventListener: (type, fn) => {
      if (!listeners.has(type)) listeners.set(type, []);
      listeners.get(type).push(fn);
    },
  };

  let esInstance = null;
  class MockEventSource {
    constructor(url) {
      this.url = url;
      this._ev = new Map();
      esInstance = this;
    }
    addEventListener(type, fn) {
      if (!this._ev.has(type)) this._ev.set(type, []);
      this._ev.get(type).push(fn);
    }
    emit(type, data = {}) {
      for (const fn of this._ev.get(type) || []) fn(data);
    }
    close() {}
  }

  let currentSource = initialSource;
  let currentEtag = '"init-etag"';
  let fileMissing = false;
  let serverSvgStatus = 200;
  let serverSvgBody = '<svg width="100" height="50"><g>server-svg</g></svg>';
  const renderCalls = [];
  let renderImpl = (lines, ok, _err, opts) => {
    renderCalls.push({ lines, opts });
    ok(`<svg width="200" height="100" onload="evil()"><script>alert(1)</script><a href="javascript:alert(2)">x</a><text>${lines.join("|")}</text></svg>`);
  };

  const storage = new Map();
  let darkMedia = false;
  const mediaListeners = [];

  const win = {
    localStorage: {
      getItem: (k) => (storage.has(k) ? storage.get(k) : null),
      setItem: (k, v) => storage.set(k, String(v)),
    },
    matchMedia: (q) => ({
      get matches() { return q.includes("dark") ? darkMedia : false; },
      addEventListener: (_, fn) => mediaListeners.push(fn),
    }),
    addEventListener: () => {},
  };

  const context = {
    window: win,
    document: doc,
    EventSource: MockEventSource,
    DOMParser: class {
      parseFromString(text) {
        return parseXml(text);
      }
    },
    navigator: { clipboard: { writeText: async () => {} } },
    setTimeout,
    clearTimeout,
    __prelivePlantumlImport: async () => ({
      renderToString: (lines, ok, err, opts) => renderImpl(lines, ok, err, opts),
    }),
    fetch: async (url, opts) => {
      if (url.includes("?render=svg")) {
        return {
          ok: serverSvgStatus === 200,
          status: serverSvgStatus,
          headers: { get: () => null },
          text: async () => serverSvgBody,
        };
      }
      if (url === `${servePrefix}${docPath}?raw=1`) {
        if (fileMissing) return { ok: false, status: 404, headers: { get: () => null }, text: async () => "" };
        if (opts?.headers?.["If-None-Match"] === currentEtag) {
          return { ok: false, status: 304, headers: { get: () => null } };
        }
        return {
          ok: true,
          status: 200,
          headers: {
            get: (k) => (k === "ETag" ? currentEtag : k === "X-Prelive-Plantuml-Raw" ? "1" : null),
          },
          text: async () => currentSource,
        };
      }
      if (Object.hasOwn(files, url)) {
        return { ok: true, status: 200, headers: { get: () => null }, text: async () => files[url] };
      }
      return { ok: false, status: 404, headers: { get: () => null }, text: async () => "" };
    },
  };
  context.globalThis = context;

  vm.runInNewContext(clientJsCode, context);

  return {
    els,
    context,
    loadedScripts,
    renderCalls,
    setRenderImpl: (fn) => { renderImpl = fn; },
    pushSource: async (next) => {
      fileMissing = false;
      currentSource = next;
      currentEtag = `"etag-${nextSeq++}"`;
      esInstance.emit("reload", { data: String(nextSeq) });
      await new Promise((r) => setTimeout(r, 30));
    },
    pushUnchangedReload: async () => {
      esInstance.emit("reload", { data: String(nextSeq++) });
      await new Promise((r) => setTimeout(r, 30));
    },
    setMissing: async (flag) => {
      fileMissing = flag;
      esInstance.emit("reload", { data: String(nextSeq++) });
      await new Promise((r) => setTimeout(r, 30));
    },
    clickTheme: async () => {
      els.themeBtn.dispatchEvent("click");
      await new Promise((r) => setTimeout(r, 30));
    },
    setServerSvg: (status, body) => {
      serverSvgStatus = status;
      serverSvgBody = body;
    },
  };
}

async function runTests() {
  // 2. Initial render sanitizes SVG and loads viz-global.js
  {
    const b = createMockBrowser();
    await new Promise((r) => setTimeout(r, 30));
    assert.equal(b.renderCalls.length, 1);
    assert.equal(b.loadedScripts[0], "/__prelive/plantuml/viz-global.js");
    const svg = b.els.canvas.querySelector("svg");
    assert.ok(svg, "SVG should be mounted");
    assert.equal(svg.getAttribute("onload"), null, "onload attribute must be stripped");
    assert.equal(svg.querySelector("script"), null, "<script> must be stripped");
    const link = svg.querySelector("a");
    assert.equal(link.getAttribute("href"), null, "javascript: href must be stripped");
    assert.equal(b.els.errorEl.hidden, true);
  }

  // 3. Syntax error preserves last valid SVG and clears on recovery
  {
    const b = createMockBrowser();
    await new Promise((r) => setTimeout(r, 30));
    assert.ok(b.els.canvas.querySelector("svg"));

    b.setRenderImpl((_lines, _ok, err) => err("Syntax Error at line 2"));
    await b.pushSource("@startuml\nbroken\n@enduml");
    assert.equal(b.els.errorEl.hidden, false);
    assert.ok(b.els.errorEl.textContent.includes("Syntax Error at line 2"));
    assert.ok(b.els.canvas.querySelector("svg"), "previous valid SVG must remain visible during transient syntax error");

    b.setRenderImpl((lines, ok) => ok(`<svg width="100" height="80"><text>RECOVERED:${lines.length}</text></svg>`));
    await b.pushSource("@startuml\nA -> B\n@enduml");
    assert.equal(b.els.errorEl.hidden, true);
    assert.ok(b.els.canvas.textContent.includes("RECOVERED:3"));
  }

  // 4. Theme switch passes dark: true to @plantuml/core, and lazy-loads themes.js / openiconic.js on demand
  {
    const b = createMockBrowser();
    await new Promise((r) => setTimeout(r, 30));
    assert.equal(b.renderCalls[0].opts.dark, false);
    assert.equal(b.loadedScripts.length, 1);

    await b.clickTheme(); // auto -> light
    await b.clickTheme(); // light -> dark
    assert.equal(b.renderCalls.at(-1).opts.dark, true);

    await b.pushSource("@startuml\n!theme cerulean\nAlice -> Bob: <&bell>\n@enduml");
    assert.ok(b.loadedScripts.includes("/__prelive/plantuml/themes.js"));
    assert.ok(b.loadedScripts.includes("/__prelive/plantuml/openiconic.js"));
  }

  // 5. PLANTUML_FILE_LOADER resolves relative !include safely and blocks traversal outside served root
  {
    const b = createMockBrowser({
      docPath: "docs/sub/main.pu",
      servePrefix: "/static/1/",
      files: {
        "/static/1/docs/common.iuml?raw=1": "skinparam monochrome true",
      },
    });
    await new Promise((r) => setTimeout(r, 30));
    const loader = b.context.PLANTUML_FILE_LOADER;
    assert.equal(typeof loader, "function");

    const okResult = await new Promise((resolve, reject) => {
      loader("../common.iuml", null, (id, text) => resolve({ id, text }), reject);
    });
    assert.deepEqual(okResult, { id: "docs/common.iuml", text: "skinparam monochrome true" });

    const blocked = await new Promise((resolve) => {
      loader("../../../etc/passwd", null, () => resolve("allowed"), (reason) => resolve(reason));
    });
    assert.ok(String(blocked).includes("Blocked include"), `expected blocked include, got: ${blocked}`);
  }

  // 6. Missing file notice + recovery via 304 and include re-render
  {
    const b = createMockBrowser({ initialSource: "@startuml\n!include common.iuml\nA -> B\n@enduml" });
    await new Promise((r) => setTimeout(r, 30));
    const before = b.renderCalls.length;
    await b.pushUnchangedReload();
    assert.equal(b.renderCalls.length, before + 1, "unchanged source with !include must re-render on reload");

    await b.setMissing(true);
    assert.equal(b.els.missingEl.hidden, false);
    assert.equal(b.els.viewport.hidden, true);
    await b.setMissing(false);
    assert.equal(b.els.missingEl.hidden, true);
    assert.equal(b.els.viewport.hidden, false);
  }

  // 7. Non-JS backend path uses ?render=svg and displays backend errors cleanly
  {
    const b = createMockBrowser({ backend: "cli" });
    await new Promise((r) => setTimeout(r, 30));
    assert.equal(b.loadedScripts.length, 0, "non-js backend must not load @plantuml/core scripts");
    assert.ok(b.els.canvas.textContent.includes("server-svg"));

    b.setServerSvg(501, "PlantUML backend 'cli' is not implemented yet.");
    await b.pushSource("@startuml\nX -> Y\n@enduml");
    assert.equal(b.els.errorEl.hidden, false);
    assert.ok(b.els.errorEl.textContent.includes("not implemented"));
  }

  console.log("PASS: All 7 PlantUML client & SRI provenance tests passed!");
}

runTests().catch((err) => {
  console.error(err);
  process.exit(1);
});
