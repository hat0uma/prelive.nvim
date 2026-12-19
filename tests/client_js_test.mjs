import assert from "node:assert/strict";
import { createHash } from "node:crypto";
import fs from "node:fs";
import path from "node:path";
import vm from "node:vm";

const asset = file => fs.readFileSync(path.resolve("assets/markdown", file), "utf8");
const digest = createHash("sha256").update(fs.readFileSync("assets/markdown/vendor/mermaid.min.js")).digest();
assert.ok(asset("vendor/MERMAID_PROVENANCE.md").includes(digest.toString("hex")), "Mermaid digest differs from provenance");
assert.ok(fs.readFileSync("lua/prelive/markdown/template.lua", "utf8").includes("sha256-" + digest.toString("base64")),
  "Mermaid digest differs from browser integrity metadata");
const clientJsCode = ['(() => { "use strict";', ...asset("client.list").trim().split(/\s+/).map(asset), "})();"].join("\n");

// Minimal DOM & Browser Environment Mock capable of executing assets/markdown/client.js directly
function createMockBrowser({
  bodyHtml = "",
  mermaidSrc = "/__prelive/mermaid.min.js",
  initialTheme = "",
  mermaidTheme = "auto",
  docPath = "doc.md",
  failFirstScriptLoad = false,
} = {}) {
  const listeners = new Map();
  let nextSeq = 1;

  class MockNode {
    constructor(nodeType) {
      this.nodeType = nodeType;
      this.parentNode = null;
      this.childNodes = [];
    }
    get isConnected() {
      let cur = this;
      while (cur) {
        if (cur === doc.documentElement || cur === doc.head || cur === doc.body) return true;
        cur = cur.parentNode;
      }
      return false;
    }
    appendChild(child) {
      if (child.parentNode) child.remove();
      child.parentNode = this;
      this.childNodes.push(child);
      return child;
    }
    insertBefore(newNode, refNode) {
      if (!refNode) return this.appendChild(newNode);
      if (newNode.parentNode) newNode.remove();
      const idx = this.childNodes.indexOf(refNode);
      if (idx === -1) return this.appendChild(newNode);
      newNode.parentNode = this;
      this.childNodes.splice(idx, 0, newNode);
      return newNode;
    }
    remove() {
      if (!this.parentNode) return;
      const idx = this.parentNode.childNodes.indexOf(this);
      if (idx !== -1) this.parentNode.childNodes.splice(idx, 1);
      this.parentNode = null;
    }
    replaceWith(newNode) {
      if (!this.parentNode) return;
      const idx = this.parentNode.childNodes.indexOf(this);
      if (idx !== -1) {
        newNode.parentNode = this.parentNode;
        this.parentNode.childNodes[idx] = newNode;
        this.parentNode = null;
      }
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
    isEqualNode(other) {
      if (!other || this.nodeType !== other.nodeType) return false;
      if (this.nodeType === 3) return this.nodeValue === other.nodeValue;
      if (this.tagName !== other.tagName) return false;
      if (this._attrs.size !== other._attrs.size) return false;
      for (const [k, v] of this._attrs) {
        if (other._attrs.get(k) !== v) return false;
      }
      if (this.childNodes.length !== other.childNodes.length) return false;
      return this.childNodes.every((c, i) => c.isEqualNode(other.childNodes[i]));
    }
  }

  class MockText extends MockNode {
    constructor(val) {
      super(3);
      this.nodeValue = val;
    }
    get textContent() {
      return this.nodeValue;
    }
    set textContent(v) {
      this.nodeValue = String(v);
    }
  }

  class MockElement extends MockNode {
    constructor(tagName) {
      super(1);
      this.tagName = tagName.toUpperCase();
      this._attrs = new Map();
      this._listeners = new Map();
      this.style = {};
      this.scrollLeft = 0;
      this.dataset = new Proxy(
        {},
        {
          get: (_, prop) => {
            const attrName = "data-" + String(prop).replace(/[A-Z]/g, (m) => "-" + m.toLowerCase());
            return this._attrs.get(attrName);
          },
          set: (_, prop, val) => {
            const attrName = "data-" + String(prop).replace(/[A-Z]/g, (m) => "-" + m.toLowerCase());
            this.setAttribute(attrName, String(val));
            return true;
          },
          deleteProperty: (_, prop) => {
            const attrName = "data-" + String(prop).replace(/[A-Z]/g, (m) => "-" + m.toLowerCase());
            this.removeAttribute(attrName);
            return true;
          },
        }
      );
      this.classList = {
        contains: (cls) => this.getAttribute("class")?.split(/\s+/).includes(cls) || false,
        add: (cls) => {
          const cur = (this.getAttribute("class") || "").split(/\s+/).filter(Boolean);
          if (!cur.includes(cls)) cur.push(cls);
          this.setAttribute("class", cur.join(" "));
        },
        remove: (cls) => {
          const cur = (this.getAttribute("class") || "").split(/\s+/).filter((c) => c && c !== cls);
          this.setAttribute("class", cur.join(" "));
        },
      };
    }
    get className() { return this.getAttribute("class") || ""; }
    set className(v) { this.setAttribute("class", v); }
    get attributes() {
      return Array.from(this._attrs.entries()).map(([name, value]) => ({ name, value }));
    }
    setAttribute(name, val) {
      this._attrs.set(name, String(val));
    }
    getAttribute(name) {
      return this._attrs.has(name) ? this._attrs.get(name) : null;
    }
    hasAttribute(name) {
      return this._attrs.has(name);
    }
    removeAttribute(name) {
      this._attrs.delete(name);
    }
    get textContent() {
      return this.childNodes.map((c) => c.textContent).join("");
    }
    set textContent(v) {
      this.childNodes = [];
      if (v !== "") this.appendChild(new MockText(String(v)));
    }
    get innerHTML() {
      return this._innerHTML || "";
    }
    set innerHTML(v) {
      this._innerHTML = String(v);
      this.childNodes = parseHtmlFragment(this._innerHTML).childNodes.map((c) => {
        c.parentNode = this;
        return c;
      });
    }
    addEventListener(type, fn) {
      if (!this._listeners.has(type)) this._listeners.set(type, []);
      this._listeners.get(type).push(fn);
    }
    dispatchEvent(type, ev = {}) {
      for (const fn of this._listeners.get(type) || []) fn(ev);
    }
    getBoundingClientRect() {
      return { top: 0, bottom: 100 };
    }
    querySelector(sel) {
      return this.querySelectorAll(sel)[0] || null;
    }
    querySelectorAll(sel) {
      const out = [];
      const match = (el) => {
        if (sel.startsWith(".")) return el.classList.contains(sel.slice(1));
        if (sel.startsWith("#")) return el.getAttribute("id") === sel.slice(1);
        if (sel.startsWith("[")) {
          const m = sel.match(/^\[([^=\]]+)(?:="([^"]*)")?\]$/);
          if (m) return m[2] !== undefined ? el.getAttribute(m[1]) === m[2] : el.hasAttribute(m[1]);
        }
        if (sel.includes(".")) {
          const [tag, cls] = sel.split(".");
          return el.tagName === tag.toUpperCase() && el.classList.contains(cls);
        }
        return el.tagName === sel.toUpperCase();
      };
      const walk = (node) => {
        for (const c of node.childNodes) {
          if (c.nodeType === 1) {
            if (match(c)) out.push(c);
            walk(c);
          }
        }
      };
      walk(this);
      return out;
    }
  }

  // Simple deterministic HTML fragment parser for test fixtures
  function parseHtmlFragment(html) {
    const root = new MockElement("div");
    const stack = [root];
    const tokenRe = /<(\/?)([a-zA-Z0-9-]+)([^>]*)>|([^<]+)/g;
    let m;
    while ((m = tokenRe.exec(html)) !== null) {
      if (m[4] !== undefined) {
        const txt = m[4].replace(/&lt;/g, "<").replace(/&gt;/g, ">").replace(/&amp;/g, "&");
        stack[stack.length - 1].appendChild(new MockText(txt));
      } else if (m[1] === "/") {
        if (stack.length > 1) stack.pop();
      } else {
        const el = new MockElement(m[2]);
        const attrRe = /([a-zA-Z0-9-]+)(?:="([^"]*)")?/g;
        let am;
        while ((am = attrRe.exec(m[3])) !== null) {
          el.setAttribute(am[1], am[2] ?? "");
        }
        stack[stack.length - 1].appendChild(el);
        if (!m[3].trim().endsWith("/")) stack.push(el);
      }
    }
    return root;
  }

  const doc = {
    documentElement: new MockElement("html"),
    head: new MockElement("head"),
    body: new MockElement("body"),
    hidden: false,
    createElement: (tag) => new MockElement(tag),
    getElementById: (id) => {
      if (id === "prelive-root") return doc.body;
      if (id === "markdown-body") return article;
      if (id === "prelive-status") return statusEl;
      if (id === "prelive-status-text") return statusTextEl;
      if (id === "prelive-theme-toggle") return themeBtn;
      if (id === "__prelive_tmp__") return lastParsedTmp;
      return null;
    },
    addEventListener: (type, fn) => {
      if (!listeners.has(type)) listeners.set(type, []);
      listeners.get(type).push(fn);
    },
  };

  if (initialTheme) doc.documentElement.dataset.theme = initialTheme;
  doc.body.setAttribute("id", "prelive-root");
  doc.body.setAttribute("data-events-url", "/events/1?gen=0");
  doc.body.setAttribute("data-fragment-url", "/static/1/doc.md?fragment=1");
  doc.body.setAttribute("data-mermaid-src", mermaidSrc);
  doc.body.setAttribute("data-doc-path", docPath);
  doc.body.setAttribute("data-mermaid-theme", mermaidTheme);

  const article = new MockElement("article");
  article.setAttribute("id", "markdown-body");
  article.innerHTML = bodyHtml;

  const themeBtn = new MockElement("button");
  themeBtn.setAttribute("id", "prelive-theme-toggle");
  const statusEl = new MockElement("div");
  const statusTextEl = new MockElement("span");

  doc.documentElement.appendChild(doc.head);
  doc.documentElement.appendChild(doc.body);
  doc.body.appendChild(article);
  doc.body.appendChild(themeBtn);

  let lastParsedTmp = null;
  let currentFragmentHtml = bodyHtml;
  let esInstance = null;
  let darkMediaMatches = false;
  const mediaListeners = [];
  const loadedScripts = [];
  const renderCalls = [];
  let mermaidRenderImpl = async (id, src) => {
    renderCalls.push({ id, src, theme: mockMermaid.lastConfig?.theme });
    return { svg: `<svg data-id="${id}">${src}</svg>` };
  };

  const mockMermaid = {
    lastConfig: null,
    initialize(cfg) {
      mockMermaid.lastConfig = cfg;
    },
    async render(id, src) {
      return mermaidRenderImpl(id, src);
    },
  };

  const storage = new Map();
  let scrollCalls = [];
  let esCreatedUrls = [];
  let esClosedCount = 0;
  let fetchErrorOnce = false;
  const win = {
    scrollY: 0,
    innerHeight: 800,
    scrollTo: (arg) => {
      scrollCalls.push(arg);
    },
    scrollBy: () => {},
    localStorage: {
      getItem: (k) => (storage.has(k) ? storage.get(k) : null),
      setItem: (k, v) => storage.set(k, String(v)),
    },
    matchMedia: (q) => {
      if (q.includes("dark")) {
        return {
          get matches() {
            return darkMediaMatches;
          },
          addEventListener: (_, fn) => mediaListeners.push(fn),
        };
      }
      return { matches: false, addEventListener: () => {} };
    },
    addEventListener: () => {},
  };

  // Intercept <script> append to doc.head so we can test lazy loading & recovery
  let scriptAttempt = 0;
  const origHeadAppend = doc.head.appendChild.bind(doc.head);
  doc.head.appendChild = (el) => {
    origHeadAppend(el);
    if (el.tagName === "SCRIPT") {
      scriptAttempt += 1;
      loadedScripts.push(el.getAttribute("src"));
      const shouldFail = failFirstScriptLoad && scriptAttempt === 1;
      queueMicrotask(() => {
        if (shouldFail) {
          el.dispatchEvent("load"); // simulate script loaded without setting window.mermaid
        } else {
          win.mermaid = mockMermaid;
          el.dispatchEvent("load");
        }
      });
    }
    return el;
  };

  class MockEventSource {
    constructor(url) {
      this.url = url;
      esCreatedUrls.push(url);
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
    close() {
      esClosedCount += 1;
    }
  }

  class MockDOMParser {
    parseFromString(html) {
      const inner = html.replace(/^<div id="__prelive_tmp__">/, "").replace(/<\/div>$/, "");
      lastParsedTmp = parseHtmlFragment(inner);
      return doc;
    }
  }

  let lastRequestHeaders = null;
  let lastResponseTag = null;
  let lastResponseBody = null;
  let reloadCalls = 0;
  let nextResponseIsFragment = true;
  const context = {
    window: win,
    document: doc,
    location: {
      reload: () => {
        reloadCalls += 1;
      },
    },
    Node: { ELEMENT_NODE: 1, TEXT_NODE: 3, COMMENT_NODE: 8 },
    CSS: { escape: (s) => s },
    EventSource: MockEventSource,
    DOMParser: MockDOMParser,
    navigator: {},
    requestAnimationFrame: (cb) => setTimeout(cb, 0),
    cancelAnimationFrame: (id) => clearTimeout(id),
    fetch: async (_url, opts) => {
      lastRequestHeaders = opts?.headers || {};
      const body = currentFragmentHtml;
      if (body !== lastResponseBody) {
        lastResponseBody = body;
        lastResponseTag = `"etag-${nextSeq++}"`;
      }
      const tag = lastResponseTag;
      if (lastRequestHeaders["If-None-Match"] === tag) return { status: 304, ok: false };
      const isFrag = nextResponseIsFragment;
      nextResponseIsFragment = true;
      return {
        ok: true,
        status: 200,
        headers: {
          get: (k) => {
            if (k === "ETag") return tag;
            if (k === "X-Prelive-Fragment") return isFrag ? "1" : null;
            return null;
          },
        },
        text: async () => {
          if (fetchErrorOnce) {
            fetchErrorOnce = false;
            throw new Error("network aborted mid-body");
          }
          return body;
        },
      };
    },
    setTimeout,
    clearTimeout,
  };
  context.window.window = win;

  vm.runInNewContext(clientJsCode, context);

  return {
    article,
    doc,
    themeBtn,
    mockMermaid,
    loadedScripts,
    renderCalls,
    scrollCalls,
    esCreatedUrls,
    getReloadCalls: () => reloadCalls,
    getEsClosedCount: () => esClosedCount,
    getLastRequestHeaders: () => lastRequestHeaders,
    getLastResponseTag: () => lastResponseTag,
    setNextNonFragment: () => {
      nextResponseIsFragment = false;
    },
    failNextFetchText: () => {
      fetchErrorOnce = true;
    },
    emitEvent: async (type, data) => {
      esInstance.emit(type, data);
      await new Promise((r) => setTimeout(r, 25));
    },
    setHidden: async (hidden) => {
      doc.hidden = hidden;
      for (const fn of listeners.get("visibilitychange") || []) fn();
      await new Promise((r) => setTimeout(r, 25));
    },
    setMermaidImpl: (fn) => {
      mermaidRenderImpl = fn;
    },
    pushUpdate: async (newHtml, gen) => {
      currentFragmentHtml = newHtml;
      esInstance.emit("reload", gen !== undefined ? { data: String(gen) } : {});
      await new Promise((r) => setTimeout(r, 25));
    },
    clickTheme: async () => {
      themeBtn.dispatchEvent("click");
      await new Promise((r) => setTimeout(r, 25));
    },
    toggleOsDark: async (isDark) => {
      darkMediaMatches = isDark;
      for (const fn of mediaListeners) fn();
      await new Promise((r) => setTimeout(r, 25));
    },
  };
}

async function runTests() {
  // 1. Lazy load: Markdown without Mermaid should NOT load mermaid.min.js
  {
    const b = createMockBrowser({ bodyHtml: "<p>plain markdown</p>" });
    await new Promise((r) => setTimeout(r, 20));
    assert.equal(b.loadedScripts.length, 0, "should not load mermaid.min.js when no diagram exists");

    // Adding a Mermaid block dynamically via live update SHOULD lazy-load & render it
    await b.pushUpdate('<p>plain markdown</p><div class="prelive-mermaid"><pre class="mermaid">graph TD; A--&gt;B</pre></div>');
    assert.equal(b.loadedScripts.length, 1, "should lazy-load mermaid.min.js when diagram appears");
    assert.equal(b.renderCalls.length, 1);
    const wrap = b.article.querySelector(".prelive-mermaid");
    assert.equal(wrap.getAttribute("data-mermaid-rendered"), "true");
    assert.ok(wrap.querySelector(".prelive-mermaid-svg"), "SVG should be rendered");
  }

  // 2. Initial render + WeakMap cache reuse when unrelated paragraph updates
  {
    const b = createMockBrowser({
      bodyHtml: '<p>intro</p><div class="prelive-mermaid"><pre class="mermaid">graph LR; X--&gt;Y</pre></div>',
    });
    await new Promise((r) => setTimeout(r, 25));
    assert.equal(b.renderCalls.length, 1, "initial page load renders Mermaid immediately");

    // Edit unrelated paragraph: Mermaid diagram must NOT re-render!
    await b.pushUpdate('<p>edited intro</p><div class="prelive-mermaid"><pre class="mermaid">graph LR; X--&gt;Y</pre></div>');
    assert.equal(b.renderCalls.length, 1, "unchanged Mermaid SVG should be reused without re-render");
  }

  // 3. Theme toggle & OS dark-mode switch re-renders Mermaid without ReferenceError
  {
    const b = createMockBrowser({
      bodyHtml: '<div class="prelive-mermaid"><pre class="mermaid">graph TD; A--&gt;B</pre></div>',
    });
    await new Promise((r) => setTimeout(r, 25));
    assert.equal(b.renderCalls[0].theme, "default");

    await b.clickTheme(); // auto -> light
    assert.equal(b.renderCalls.length, 1, "default -> light keeps default mermaid theme");

    await b.clickTheme(); // light -> dark
    assert.equal(b.renderCalls.length, 2, "switching to dark must re-render Mermaid");
    assert.equal(b.renderCalls[1].theme, "dark");

    await b.clickTheme(); // dark -> auto (OS is light)
    assert.equal(b.renderCalls.length, 3);
    assert.equal(b.renderCalls[2].theme, "default");

    await b.toggleOsDark(true);
    assert.equal(b.renderCalls.length, 4, "OS prefers-color-scheme change in auto mode re-renders");
    assert.equal(b.renderCalls[3].theme, "dark");
  }

  // 4. Empty Mermaid block clears previous SVG & error
  {
    const b = createMockBrowser({
      bodyHtml: '<div class="prelive-mermaid"><pre class="mermaid">graph TD; A--&gt;B</pre></div>',
    });
    await new Promise((r) => setTimeout(r, 25));
    assert.ok(b.article.querySelector(".prelive-mermaid-svg"));

    await b.pushUpdate('<div class="prelive-mermaid"><pre class="mermaid">   </pre></div>');
    const wrap = b.article.querySelector(".prelive-mermaid");
    assert.equal(wrap.querySelector(".prelive-mermaid-svg"), null, "empty source must clear old SVG");
    assert.equal(wrap.getAttribute("data-mermaid-rendered"), null);
  }

  // 5. Syntax error feedback & recovery
  {
    const b = createMockBrowser({
      bodyHtml: '<div class="prelive-mermaid"><pre class="mermaid">bad syntax</pre></div>',
    });
    let attempts = 0;
    b.setMermaidImpl(async () => {
      attempts++;
      throw new Error("Parse error on line 1");
    });
    await new Promise((r) => setTimeout(r, 25));
    const errBox = b.article.querySelector(".prelive-mermaid-error");
    assert.ok(errBox && errBox.textContent.includes("Parse error on line 1"));
    await b.pushUpdate('<div class="prelive-mermaid" data-source-line="7"><pre class="mermaid">bad syntax</pre></div><p>edit</p>');
    assert.equal(attempts, 1);
    assert.ok(errBox.textContent.includes("Markdown line 8"));

    b.setMermaidImpl(async (id, src) => ({ svg: `<svg data-id="${id}">${src}</svg>` }));
    await b.pushUpdate('<div class="prelive-mermaid"><pre class="mermaid">graph TD; A--&gt;B</pre></div>');
    assert.equal(b.article.querySelector(".prelive-mermaid-error"), null, "error clears on valid syntax");
    assert.ok(b.article.querySelector(".prelive-mermaid-svg"), "valid SVG renders on recovery");
  }

  // 6. Concurrent async render serialization: stale slow render never overwrites newer edit
  {
    const b = createMockBrowser({
      bodyHtml: '<div class="prelive-mermaid"><pre class="mermaid">slow_old</pre></div>',
    });
    let resolveSlow;
    b.setMermaidImpl(async (id, src) => {
      if (src === "slow_old") {
        await new Promise((r) => {
          resolveSlow = r;
        });
        return { svg: `<svg>STALE_OLD</svg>` };
      }
      return { svg: `<svg>FRESH_${src}</svg>` };
    });

    await new Promise((r) => setTimeout(r, 10)); // wait for slow_old to start awaiting render()
    // Push newer edit while slow_old is still awaiting
    await b.pushUpdate('<div class="prelive-mermaid"><pre class="mermaid">fast_new</pre></div>');
    // Finish the stale render
    resolveSlow();
    await new Promise((r) => setTimeout(r, 40));

    const svgBox = b.article.querySelector(".prelive-mermaid-svg");
    assert.ok(svgBox, "fresh SVG must exist");
    assert.ok(svgBox.innerHTML.includes("FRESH_fast_new"), `expected FRESH_fast_new, got ${svgBox.innerHTML}`);
    assert.ok(!svgBox.innerHTML.includes("STALE_OLD"), "stale render must be discarded");
  }

  // 7. Replacing a Mermaid container <div> with a normal <div> removes leftover SVG, error, and data-mermaid-rendered
  {
    const b = createMockBrowser({
      bodyHtml: '<div class="prelive-mermaid"><pre class="mermaid">graph TD; A--&gt;B</pre></div>',
    });
    await new Promise((r) => setTimeout(r, 25));
    const initialWrap = b.article.querySelector(".prelive-mermaid");
    assert.ok(initialWrap, "initial Mermaid container should exist");
    assert.equal(initialWrap.getAttribute("data-mermaid-rendered"), "true");
    assert.ok(initialWrap.querySelector(".prelive-mermaid-svg"), "initial SVG should exist");

    await b.pushUpdate('<div class="plain-box"><p>normal div content</p></div>');
    assert.equal(b.article.querySelector(".prelive-mermaid"), null, "Mermaid container class must be gone");
    assert.equal(b.article.querySelector(".prelive-mermaid-svg"), null, "leftover Mermaid SVG must not remain");
    assert.equal(b.article.querySelector(".prelive-mermaid-error"), null, "leftover Mermaid error must not remain");
    const plainDiv = b.article.querySelector(".plain-box");
    assert.ok(plainDiv, "new normal div should exist");
    assert.equal(plainDiv.getAttribute("data-mermaid-rendered"), null, "data-mermaid-rendered must not remain");
    assert.equal(plainDiv.textContent, "normal div content");

    // Also verify an errored Mermaid container changing into a plain <div> leaves no error box
    b.setMermaidImpl(async () => {
      throw new Error("Syntax boom");
    });
    await b.pushUpdate('<div class="prelive-mermaid"><pre class="mermaid">bad</pre></div>');
    assert.ok(b.article.querySelector(".prelive-mermaid-error"), "error box should appear");

    await b.pushUpdate('<div class="plain-box-2"><p>recovered plain div</p></div>');
    assert.equal(b.article.querySelector(".prelive-mermaid-error"), null, "leftover error box must not remain");
    const plainDiv2 = b.article.querySelector(".plain-box-2");
    assert.ok(plainDiv2, "second normal div should exist");
    assert.equal(plainDiv2.getAttribute("data-mermaid-rendered"), null, "data-mermaid-rendered must not remain");
    assert.equal(plainDiv2.textContent, "recovered plain div");
  }

  // 8. Mermaid suppressErrorRendering, failed script load cleanup/recovery, cursor doc scoping, ETag commit, visibility SSE
  {
    const b = createMockBrowser({
      bodyHtml: '<div class="prelive-mermaid" data-source-line="1"><pre class="mermaid">graph TD; A--&gt;B</pre></div>',
      docPath: "docs/a.md",
      failFirstScriptLoad: true,
    });
    await new Promise((r) => setTimeout(r, 25));
    // First load failed because window.mermaid wasn't defined -> script removed and error shown
    assert.equal(b.doc.head.querySelectorAll("script").length, 0, "failed script tag must be removed");
    assert.ok(b.article.querySelector(".prelive-mermaid-error"), "load error should be displayed");

    // Next update retries loading Mermaid and succeeds with suppressErrorRendering: true
    await b.pushUpdate('<div class="prelive-mermaid" data-source-line="1"><pre class="mermaid">graph TD; A--&gt;C</pre></div>', 5);
    assert.equal(b.mockMermaid.lastConfig?.suppressErrorRendering, true, "suppressErrorRendering must be enabled");
    assert.ok(b.article.querySelector(".prelive-mermaid-svg"), "recovered Mermaid SVG must render");

    // Cursor event for another doc must be ignored; matching doc scrolls
    b.scrollCalls.length = 0;
    await b.emitEvent("cursor", { data: JSON.stringify({ line: 1, doc: "docs/other.md" }) });
    assert.equal(b.scrollCalls.length, 0, "cursor event for unrelated doc must be ignored");

    // Failed res.text() must NOT commit the new ETag
    const prevEtag = b.getLastResponseTag();
    assert.ok(prevEtag);
    const retryBody = '<p data-source-line="1">after recovery</p>';
    b.failNextFetchText();
    await b.pushUpdate(retryBody, 6);
    assert.notEqual(b.getLastResponseTag(), prevEtag);
    assert.ok(b.article.querySelector(".prelive-mermaid-svg"));
    await b.pushUpdate(retryBody, 7);
    assert.equal(b.getLastRequestHeaders()["If-None-Match"], prevEtag);
    assert.equal(b.article.textContent, "after recovery");

    // Non-fragment HTML response (e.g. index.html without X-Prelive-Fragment: 1) must reload instead of morphing
    const reloadsBefore = b.getReloadCalls();
    b.setNextNonFragment();
    await b.pushUpdate("<!-- comment --><head></head><body><p>static index</p></body>", 8);
    assert.equal(b.getReloadCalls(), reloadsBefore + 1, "missing X-Prelive-Fragment must trigger location.reload()");
    assert.equal(b.article.textContent, "after recovery", "non-fragment response must not overwrite markdown DOM");

    // Visibility hide closes SSE and show reconnects with updated gen=8
    const closedBefore = b.getEsClosedCount();
    await b.setHidden(true);
    assert.ok(b.getEsClosedCount() > closedBefore, "hiding tab must close EventSource");
    await b.setHidden(false);
    assert.ok(b.esCreatedUrls.at(-1).includes("gen=8"), `expected reconnect with gen=8, got ${b.esCreatedUrls.at(-1)}`);
  }

  // A fixed diagram theme is independent of preview and system changes.
  {
    const b = createMockBrowser({
      mermaidTheme: "forest",
      bodyHtml: '<div class="prelive-mermaid"><pre class="mermaid">graph TD; A--&gt;B</pre></div>',
    });
    await new Promise((r) => setTimeout(r, 25));
    await b.toggleOsDark(true);
    await b.clickTheme();
    assert.deepEqual(b.renderCalls.map(call => call.theme), ["forest"]);
  }

  console.log("PASS: All 9 client.js Mermaid & DOM morphing integration scenarios passed!");
}

runTests().catch((err) => {
  console.error(err);
  process.exit(1);
});
