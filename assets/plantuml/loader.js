function resolveRelativePosixPath(baseFile, relPath) {
  const raw = String(relPath || "").replace(/\\/g, "/");
  if (!raw || raw.startsWith("/") || /^[a-zA-Z][a-zA-Z0-9+.-]*:/.test(raw)) {
    return null;
  }
  const baseParts = String(baseFile || "").replace(/\\/g, "/").split("/").filter(Boolean);
  if (baseParts.length > 0) baseParts.pop();
  const stack = [...baseParts];
  for (const seg of raw.split("/")) {
    if (!seg || seg === ".") continue;
    if (seg === "..") {
      if (stack.length === 0) return null;
      stack.pop();
    } else {
      stack.push(seg);
    }
  }
  return stack.length > 0 ? stack.join("/") : null;
}

function encodeUrlSegments(posixPath) {
  return posixPath.split("/").map((seg) => encodeURIComponent(seg)).join("/");
}

function createRuntimeLoader(config) {
  let vizPromise = null;
  let enginePromise = null;
  let themesPromise = null;
  let openIconicPromise = null;

  function loadClassicScript(url, integrity) {
    return new Promise((resolve, reject) => {
      const script = document.createElement("script");
      if (integrity) script.integrity = integrity;
      script.referrerPolicy = "no-referrer";
      script.src = url;
      script.async = true;
      script.addEventListener("load", () => resolve());
      script.addEventListener("error", () => {
        script.remove();
        reject(new Error(`Failed to load script: ${url}`));
      });
      document.head.appendChild(script);
    });
  }

  function installFileLoader() {
    if (!config.allowLocalInclude || !config.servePrefix) {
      delete globalThis.PLANTUML_FILE_LOADER;
      return;
    }
    const prefix = config.servePrefix.endsWith("/") ? config.servePrefix : `${config.servePrefix}/`;
    globalThis.PLANTUML_FILE_LOADER = async (reqPath, fromId, ok, fail) => {
      const baseFile = fromId || config.docPath || "";
      const resolved = resolveRelativePosixPath(baseFile, reqPath);
      if (!resolved) {
        fail(`Blocked include outside served root: ${reqPath}`);
        return;
      }
      const url = `${prefix}${encodeUrlSegments(resolved)}?raw=1`;
      try {
        const res = await fetch(url, { method: "GET", cache: "no-store" });
        if (!res.ok) {
          fail(`Failed to include ${reqPath} (HTTP ${res.status})`);
          return;
        }
        const text = await res.text();
        ok(resolved, text);
      } catch (err) {
        fail(err && err.message ? err.message : String(err));
      }
    };
  }

  async function ensureVizLoaded() {
    if (globalThis.PLANTUML_VIZ || (typeof globalThis.Viz !== "undefined" && typeof globalThis.Viz.instance === "function")) {
      return;
    }
    if (!vizPromise) {
      const vizUrl = `${config.jsBase}viz-global.js`;
      vizPromise = loadClassicScript(vizUrl, config.vizIntegrity).catch((err) => {
        vizPromise = null;
        throw err;
      });
    }
    await vizPromise;
  }

  async function ensureEngine() {
    if (config.stdlibBase) {
      globalThis.PLANTUML_STDLIB_BASE = config.stdlibBase;
    }
    installFileLoader();
    await ensureVizLoaded();

    if (!enginePromise) {
      const modUrl = `${config.jsBase}plantuml.js`;
      const loader = typeof config.importModule === "function"
        ? config.importModule
        : (u) => import(u);
      enginePromise = Promise.resolve()
        .then(() => loader(modUrl))
        .then((mod) => {
          if (!mod || typeof mod.renderToString !== "function") {
            throw new Error("PlantUML module does not export renderToString()");
          }
          return mod;
        })
        .catch((err) => {
          enginePromise = null;
          throw err;
        });
    }
    return enginePromise;
  }

  async function ensureOptionalAssets(source) {
    if (/^\s*!theme\b/im.test(source) && !globalThis.PLANTUML_THEMES) {
      if (!themesPromise) {
        themesPromise = loadClassicScript(`${config.jsBase}themes.js`, config.themesIntegrity).catch(() => {
          themesPromise = null;
        });
      }
      await themesPromise;
    }
    if (/<&[a-z0-9-]+>/i.test(source) && !globalThis.PLANTUML_OPENICONIC) {
      if (!openIconicPromise) {
        openIconicPromise = loadClassicScript(`${config.jsBase}openiconic.js`, config.openIconicIntegrity).catch(() => {
          openIconicPromise = null;
        });
      }
      await openIconicPromise;
    }
  }

  return { ensureEngine, ensureOptionalAssets };
}
