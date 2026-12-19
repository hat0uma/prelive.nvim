local md_template = require("prelive.markdown.template")
local util = require("prelive.util")

--- PlantUML preview HTML shell, asset loader, and source resolver.
--- @class prelive.plantuml.Template
local M = {}

M.CSS_PATH = "/__prelive/plantuml.css"
M.JS_PATH = "/__prelive/plantuml.js"
M.VENDOR_PREFIX = "/__prelive/plantuml/"
M.STDLIB_PREFIX = "/__prelive/plantuml/stdlib/"
M.BUNDLED_VERSION = "1.2026.10"

M.BUNDLED_INTEGRITY = {
  ["plantuml.js"] = "sha256-xmZHmaqkZDGbXhBwpphQuTp+oj7kGiPpIKjyCG59ohw=",
  ["viz-global.js"] = "sha256-/Gyi3oPdTj/Kln1SFBInd4kKXNGrEBEVofcW/ITm3F4=",
  ["themes.js"] = "sha256-a20u8VkKKd/CTBRitW39OzF1dyTaNievXqFdwemRu20=",
  ["openiconic.js"] = "sha256-s0ptfAMVrUwdeAvP6S57+omrvU+iCuQZ40CfHMT1bFI=",
}

M.VENDOR_FILES = {
  ["plantuml.js"] = true,
  ["viz-global.js"] = true,
  ["themes.js"] = true,
  ["openiconic.js"] = true,
}

local CSS_CACHE = nil
local JS_CACHE = nil
local VENDOR_CACHE = {}

local function get_plugin_root()
  local source = debug.getinfo(1, "S").source
  local this_file = source:sub(1, 1) == "@" and source:sub(2) or source
  local norm = this_file:gsub("\\", "/")
  return norm:match("^(.*)/lua/prelive/plantuml/template%.lua$") or "."
end

local PLUGIN_ROOT = get_plugin_root()

local function ensure_trailing_slash(str)
  if vim.endswith(str, "/") then
    return str
  end
  return str .. "/"
end

local function is_network_or_uri_scheme(path)
  local norm = path:gsub("\\", "/")
  local drive = norm:match("^%a:/") and not norm:match("^%a://")
  return norm:match("^//") ~= nil or (not drive and norm:match("^%a[%w+.-]*:") ~= nil)
end

--- Return CSS stylesheet loaded from `assets/plantuml/style.css`.
--- @return string
function M.get_css()
  if CSS_CACHE == nil then
    CSS_CACHE = md_template.load_asset("assets/plantuml/style.css")
  end
  return CSS_CACHE
end

--- Return concatenated client JS loaded from `assets/plantuml/client.list`.
--- @return string
function M.get_js()
  if JS_CACHE == nil then
    local parts = { '(() => { "use strict";' }
    for file in md_template.load_asset("assets/plantuml/client.list"):gmatch("%S+") do
      parts[#parts + 1] = md_template.load_asset("assets/plantuml/" .. file)
    end
    parts[#parts + 1] = "})();"
    JS_CACHE = table.concat(parts, "\n")
  end
  return JS_CACHE
end

--- Return filesystem path to a whitelisted bundled vendor file.
--- @param filename string
--- @return string?
function M.get_bundled_vendor_path(filename)
  if not M.VENDOR_FILES[filename] then
    return nil
  end
  return PLUGIN_ROOT .. "/assets/plantuml/vendor/" .. filename
end

--- Lazily load and cache a bundled PlantUML vendor file.
--- @param filename string
--- @return string?
function M.get_vendor_asset(filename)
  if not M.VENDOR_FILES[filename] then
    return nil
  end
  if VENDOR_CACHE[filename] ~= nil then
    return VENDOR_CACHE[filename]
  end
  local full_path = M.get_bundled_vendor_path(filename)
  if not full_path then
    return nil
  end
  local f = io.open(full_path, "rb")
  if not f then
    return nil
  end
  local content = f:read("*a")
  f:close()
  if type(content) == "string" and #content > 0 then
    VENDOR_CACHE[filename] = content
    return content
  end
  return nil
end

--- Classify `plantuml.js` configuration into a canonical descriptor.
--- Supports bundled default, local directory path, or HTTPS base URL.
--- @param js_cfg? { src?: string }
--- @return { kind: "bundled"|"local"|"https", base_url: string, dir?: string, csp_origin?: string, invalid_url?: string }
function M.resolve_js_source(js_cfg)
  local configured = js_cfg and js_cfg.src or nil
  if type(configured) == "string" and configured ~= "" then
    local origin = md_template.extract_https_origin(configured)
    if origin then
      local base = configured:gsub("/plantuml%.js$", "/")
      return {
        kind = "https",
        base_url = ensure_trailing_slash(base),
        csp_origin = origin,
      }
    end
    if is_network_or_uri_scheme(configured) then
      return {
        kind = "bundled",
        base_url = M.VENDOR_PREFIX,
        invalid_url = configured,
      }
    end
    local resolved = util.normalize_dir(vim.fn.fnamemodify(configured, ":p"))
    if resolved:match("/plantuml%.js$") then
      resolved = vim.fs.dirname(resolved)
    end
    return {
      kind = "local",
      base_url = M.VENDOR_PREFIX,
      dir = resolved,
    }
  end
  return {
    kind = "bundled",
    base_url = M.VENDOR_PREFIX,
  }
end

--- Classify `plantuml.js.stdlib_base` configuration into a canonical descriptor.
--- @param js_cfg? { stdlib_base?: string }
--- @return { enabled: boolean, kind: "disabled"|"local"|"https", base_url?: string, dir?: string, csp_origin?: string, invalid_url?: string }
function M.resolve_stdlib_source(js_cfg)
  local configured = js_cfg and js_cfg.stdlib_base or nil
  if type(configured) ~= "string" or configured == "" then
    return { enabled = false, kind = "disabled" }
  end
  local origin = md_template.extract_https_origin(configured)
  if origin then
    return {
      enabled = true,
      kind = "https",
      base_url = ensure_trailing_slash(configured),
      csp_origin = origin,
    }
  end
  if is_network_or_uri_scheme(configured) then
    return {
      enabled = false,
      kind = "disabled",
      invalid_url = configured,
    }
  end
  return {
    enabled = true,
    kind = "local",
    base_url = M.STDLIB_PREFIX,
    dir = util.normalize_dir(vim.fn.fnamemodify(configured, ":p")),
  }
end

--- Build a strict Content-Security-Policy header for PlantUML preview pages.
--- Keeps `script-src` free of `'unsafe-inline'` and `'unsafe-eval'`.
--- @param opts? { backend?: string, js_origin?: string, stdlib_origin?: string }
--- @return string
function M.build_csp_header(opts)
  opts = opts or {}
  local is_js_backend = (opts.backend or "js") == "js"
  local script_parts = { "'self'" }
  local connect_parts = { "'self'" }
  local seen_origins = {}

  local function add_origin(raw_url)
    local origin = md_template.extract_https_origin(raw_url)
    if origin and not seen_origins[origin] then
      seen_origins[origin] = true
      script_parts[#script_parts + 1] = origin
      connect_parts[#connect_parts + 1] = origin
    end
  end

  if is_js_backend then
    -- viz-global.js compiles Graphviz WebAssembly; no 'unsafe-eval' is required for the JS engine.
    script_parts[#script_parts + 1] = "'wasm-unsafe-eval'"
    add_origin(opts.js_origin)
    add_origin(opts.stdlib_origin)
  end

  return table.concat({
    "default-src 'none'",
    "script-src " .. table.concat(script_parts, " "),
    "style-src 'self' 'unsafe-inline'",
    "img-src 'self' data: blob:",
    "font-src 'self' data:",
    "connect-src " .. table.concat(connect_parts, " "),
    "base-uri 'none'",
    "form-action 'none'",
    "frame-ancestors 'none'",
    "object-src 'none'",
  }, "; ")
end

--- Render full HTML document for a PlantUML preview page.
--- @param opts { title: string, events_url: string, source_url: string, svg_url: string, etag?: string, theme?: string, backend?: string, js_base?: string, bundled_js?: boolean, stdlib_base?: string, allow_local_include?: boolean, max_svg_size?: integer, doc_path?: string, serve_prefix?: string, initial_source?: string }
--- @return string
function M.render_page(opts)
  local title = util.escape_html(opts.title or "PlantUML Preview")
  local theme_attr = (opts.theme == "light" or opts.theme == "dark") and (' data-theme="' .. opts.theme .. '"') or ""
  local events_url = util.escape_html(opts.events_url or "")
  local source_url = util.escape_html(opts.source_url or "")
  local svg_url = util.escape_html(opts.svg_url or "")
  local etag = util.escape_html(opts.etag or "")
  local backend = util.escape_html(opts.backend or "js")
  local js_base = util.escape_html(opts.js_base or M.VENDOR_PREFIX)
  local stdlib_base = util.escape_html(opts.stdlib_base or "")
  local allow_local_include = opts.allow_local_include == false and "false" or "true"
  local max_svg_size = tostring(opts.max_svg_size or 8192)
  local doc_path = util.escape_html(opts.doc_path or "")
  local serve_prefix = util.escape_html(opts.serve_prefix or "")
  local plantuml_integrity = opts.bundled_js and M.BUNDLED_INTEGRITY["plantuml.js"] or ""
  local viz_integrity = opts.bundled_js and M.BUNDLED_INTEGRITY["viz-global.js"] or ""
  local themes_integrity = opts.bundled_js and M.BUNDLED_INTEGRITY["themes.js"] or ""
  local openiconic_integrity = opts.bundled_js and M.BUNDLED_INTEGRITY["openiconic.js"] or ""
  local initial_source = util.escape_html(opts.initial_source or "")
  local modulepreload = ""
  if (opts.backend or "js") == "js" and opts.bundled_js and plantuml_integrity ~= "" then
    modulepreload = string.format(
      '  <link rel="modulepreload" href="%splantuml.js" integrity="%s">\n',
      js_base,
      plantuml_integrity
    )
  end

  return table.concat({
    "<!DOCTYPE html>\n",
    '<html lang="en"',
    theme_attr,
    ">\n",
    "<head>\n",
    '  <meta charset="utf-8">\n',
    '  <meta name="viewport" content="width=device-width, initial-scale=1">\n',
    "  <title>",
    title,
    "</title>\n",
    '  <link rel="icon" href="data:,">\n',
    '  <link rel="stylesheet" href="',
    M.CSS_PATH,
    '">\n',
    modulepreload,
    '  <script src="',
    M.JS_PATH,
    '" defer></script>\n',
    "</head>\n",
    '<body id="prelive-plantuml-root" data-events-url="',
    events_url,
    '" data-source-url="',
    source_url,
    '" data-svg-url="',
    svg_url,
    '" data-etag="',
    etag,
    '" data-backend="',
    backend,
    '" data-js-base="',
    js_base,
    '" data-plantuml-integrity="',
    plantuml_integrity,
    '" data-viz-integrity="',
    viz_integrity,
    '" data-themes-integrity="',
    themes_integrity,
    '" data-openiconic-integrity="',
    openiconic_integrity,
    '" data-stdlib-base="',
    stdlib_base,
    '" data-allow-local-include="',
    allow_local_include,
    '" data-max-svg-size="',
    max_svg_size,
    '" data-doc-path="',
    doc_path,
    '" data-serve-prefix="',
    serve_prefix,
    '" data-title="',
    title,
    '">\n',
    '  <header class="puml-toolbar" role="toolbar" aria-label="PlantUML viewer controls">\n',
    '    <div class="puml-title" id="puml-title">',
    title,
    "</div>\n",
    '    <div class="puml-tools">\n',
    '      <button id="puml-zoom-out" type="button" aria-label="Zoom out">&minus;</button>\n',
    '      <button id="puml-zoom-reset" type="button" aria-label="Reset zoom">100%</button>\n',
    '      <button id="puml-zoom-in" type="button" aria-label="Zoom in">+</button>\n',
    '      <button id="puml-fit" type="button" aria-label="Fit diagram">Fit</button>\n',
    '      <span class="puml-sep" aria-hidden="true"></span>\n',
    '      <button id="puml-source-toggle" type="button" aria-pressed="false" aria-label="Toggle PlantUML source">Source</button>\n',
    '      <button id="puml-copy" type="button" aria-label="Copy PlantUML source">Copy</button>\n',
    '      <button id="puml-save-svg" type="button" aria-label="Download SVG">SVG</button>\n',
    '      <button id="puml-save-png" type="button" aria-label="Download PNG">PNG</button>\n',
    '      <span class="puml-sep" aria-hidden="true"></span>\n',
    '      <button id="prelive-theme-toggle" class="prelive-theme-btn" type="button" aria-label="Switch theme">Auto</button>\n',
    '      <div id="prelive-status" class="prelive-status" data-state="reconnecting" aria-live="polite">',
    '<span class="prelive-status-dot"></span><span id="prelive-status-text">Connecting</span></div>\n',
    "    </div>\n",
    "  </header>\n",
    '  <main class="puml-stage">\n',
    '    <div id="puml-error" class="puml-error" role="alert" hidden></div>\n',
    '    <div id="puml-missing" class="puml-notice" role="status" hidden>File not found. Waiting for it to be restored&hellip;</div>\n',
    '    <div id="puml-loading" class="puml-notice" role="status">Rendering PlantUML&hellip;</div>\n',
    '    <div id="puml-viewport" class="puml-viewport" tabindex="0"><div id="puml-canvas" class="puml-canvas"></div></div>\n',
    '    <section id="puml-source-pane" class="puml-source-pane" hidden><pre id="puml-source" class="puml-source">',
    initial_source,
    "</pre></section>\n",
    "  </main>\n",
    "</body>\n",
    "</html>\n",
  })
end

return M

-- vim:ts=2:sts=2:sw=2:et:ai:si:sta:
