local util = require("prelive.util")

--- Markdown preview HTML shell and asset loader (CSS/JS stored in `assets/markdown/`).
--- @class prelive.markdown.Template
local M = {}

M.CSS_PATH = "/__prelive/md.css"
M.JS_PATH = "/__prelive/md.js"
M.MERMAID_JS_PATH = "/__prelive/mermaid.min.js"
local BUNDLED_INTEGRITY = "sha256-WB7X10vZBI0OOpE2OSfXLvIpQtdyJUayf3zCnjU5Drg="

--- Resolve plugin root directory from this module's path and read an asset once at load time.
--- Eager loading keeps `get_css()` / `get_js()` O(1) and fast-event-loop safe.
--- @param rel_path string
--- @return string
local function get_plugin_root()
  local source = debug.getinfo(1, "S").source
  local this_file = source:sub(1, 1) == "@" and source:sub(2) or source
  local norm = this_file:gsub("\\", "/")
  return norm:match("^(.*)/lua/prelive/markdown/template%.lua$") or "."
end

local PLUGIN_ROOT = get_plugin_root()

--- Read a bundled plugin asset relative to the repository root.
--- @param rel_path string
--- @return string
function M.load_asset(rel_path)
  local full_path = PLUGIN_ROOT .. "/" .. rel_path
  local f, err = io.open(full_path, "rb")
  if not f then
    error(string.format("prelive: failed to load asset '%s': %s", full_path, tostring(err)))
  end
  local content = f:read("*a")
  f:close()
  return content or ""
end

local CSS = M.load_asset("assets/markdown/style.css")
-- Keep a single script request and private scope without a build-time dependency.
local function load_client()
  local parts = { '(() => { "use strict";' }
  for file in M.load_asset("assets/markdown/client.list"):gmatch("%S+") do
    parts[#parts + 1] = M.load_asset("assets/markdown/" .. file)
  end
  parts[#parts + 1] = "})();"
  return table.concat(parts, "\n")
end
local JS = load_client()
local MERMAID_JS = nil

--- Return filesystem path to the bundled offline Mermaid library.
--- @return string
function M.get_bundled_mermaid_path()
  return PLUGIN_ROOT .. "/assets/markdown/vendor/mermaid.min.js"
end

--- Lazily load and cache bundled Mermaid JS (avoids startup memory cost until requested).
--- Transient read failures are not cached so subsequent requests can retry.
--- @return string?
function M.get_mermaid_js()
  if MERMAID_JS ~= nil then
    return MERMAID_JS
  end
  local f = io.open(M.get_bundled_mermaid_path(), "rb")
  if not f then
    return nil
  end
  local content = f:read("*a")
  f:close()
  if type(content) == "string" and #content > 0 then
    MERMAID_JS = content
    return MERMAID_JS
  end
  return nil
end

--- Extract and strictly validate `https://host[:port]` origin for CSP allowlisting.
--- Rejects whitespace, control characters, semicolons, userinfo, and invalid authorities.
--- @param url? string
--- @return string?
function M.extract_https_origin(url)
  if type(url) ~= "string" or url == "" or url:find("[%s%c;,'\"<>]") then
    return nil
  end
  local rest = url:match("^https://(.+)$")
  if not rest then
    return nil
  end
  local authority = rest:match("^([^/%?#]+)")
  if not authority or authority:find("@", 1, true) then
    return nil
  end
  local ipv6, port = authority:match("^(%[[%x:]+%]):?(%d*)$")
  if ipv6 then
    if port ~= "" then
      local p = tonumber(port)
      if not p or p < 1 or p > 65535 then
        return nil
      end
      return "https://" .. ipv6:lower() .. ":" .. port
    end
    return "https://" .. ipv6:lower()
  end
  local host, hport = authority:match("^([%w%.%-]+):?(%d*)$")
  if not host or host:match("^%-") or host:match("%-$") then
    return nil
  end
  if authority:find(":", 1, true) and hport == "" then
    return nil
  end
  if hport ~= "" then
    local p = tonumber(hport)
    if not p or p < 1 or p > 65535 then
      return nil
    end
    return "https://" .. host:lower() .. ":" .. hport
  end
  return "https://" .. host:lower()
end

--- Classify `markdown.mermaid` configuration once into a canonical descriptor.
--- @param mermaid_cfg? { enabled?: boolean, src?: string }
--- @return { enabled: boolean, kind: "disabled"|"https"|"local"|"bundled", url?: string, path?: string, csp_origin?: string, invalid_url?: string }
function M.resolve_mermaid_source(mermaid_cfg)
  if not mermaid_cfg or mermaid_cfg.enabled == false then
    return { enabled = false, kind = "disabled" }
  end
  local configured = mermaid_cfg.src
  if type(configured) == "string" and configured ~= "" then
    local origin = M.extract_https_origin(configured)
    if origin then
      return {
        enabled = true,
        kind = "https",
        url = configured,
        csp_origin = origin,
      }
    end
    -- Classify before fnamemodify, which can resolve UNC paths on Windows.
    local path = configured:gsub("\\", "/")
    local drive = path:match("^%a:/") and not path:match("^%a://")
    if path:match("^//") or (not drive and path:match("^%a[%w+.-]*:")) then
      return {
        enabled = true,
        kind = "bundled",
        url = M.MERMAID_JS_PATH,
        invalid_url = configured,
      }
    end
    return {
      enabled = true,
      kind = "local",
      url = M.MERMAID_JS_PATH,
      path = util.normalize_dir(vim.fn.fnamemodify(configured, ":p")),
    }
  end
  return {
    enabled = true,
    kind = "bundled",
    url = M.MERMAID_JS_PATH,
  }
end

--- Build a strict Content-Security-Policy header for Markdown preview pages.
--- Keeps `script-src` free of `'unsafe-inline'` and `'unsafe-eval'`.
--- @param opts? { allow_remote_images?: boolean, mermaid_enabled?: boolean, mermaid_src?: string }
--- @return string
function M.build_csp_header(opts)
  opts = opts or {}
  local img_src = opts.allow_remote_images == false and "'self' data:" or "'self' data: https:"
  local script_src = "'self'"
  local style_src = "'self'"
  if opts.mermaid_enabled then
    local origin = M.extract_https_origin(opts.mermaid_src)
    if origin then
      script_src = script_src .. " " .. origin
    end
    -- Mermaid embeds <style> inside rendered SVGs
    style_src = "'self' 'unsafe-inline'"
  end
  return table.concat({
    "default-src 'none'",
    "script-src " .. script_src,
    "style-src " .. style_src,
    "img-src " .. img_src,
    "font-src 'self' data:",
    "connect-src 'self'",
    "base-uri 'none'",
    "form-action 'none'",
    "frame-ancestors 'none'",
    "object-src 'none'",
  }, "; ")
end

--- Return embedded CSS stylesheet loaded from `assets/markdown/style.css`.
--- @return string
function M.get_css()
  return CSS
end

--- Return client JS loaded from `assets/markdown/client.js`.
--- @return string
function M.get_js()
  return JS
end

--- Render full HTML document wrapping a rendered Markdown fragment.
--- @param opts { title: string, body_html: string, events_url: string, fragment_url: string, etag?: string, theme?: string, sync_scroll?: boolean, mermaid_src?: string, mermaid_theme?: string, bundled_mermaid?: boolean, doc_path?: string }
--- @return string
function M.render_page(opts)
  local title = util.escape_html(opts.title or "Markdown Preview")
  local theme_attr = (opts.theme == "light" or opts.theme == "dark") and (' data-theme="' .. opts.theme .. '"') or ""
  local events_url = util.escape_html(opts.events_url or "")
  local fragment_url = util.escape_html(opts.fragment_url or "")
  local etag = util.escape_html(opts.etag or "")
  local sync_scroll = opts.sync_scroll == false and "false" or "true"
  local mermaid_src_attr = ""
  if type(opts.mermaid_src) == "string" and opts.mermaid_src ~= "" then
    mermaid_src_attr = util.escape_html(opts.mermaid_src)
  end
  local doc_path_attr = type(opts.doc_path) == "string" and util.escape_html(opts.doc_path) or ""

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
    '  <link rel="stylesheet" href="',
    M.CSS_PATH,
    '">\n',
    '  <script src="',
    M.JS_PATH,
    '" defer></script>\n',
    "</head>\n",
    '<body id="prelive-root" data-events-url="',
    events_url,
    '" data-fragment-url="',
    fragment_url,
    '" data-etag="',
    etag,
    '" data-sync-scroll="',
    sync_scroll,
    '" data-mermaid-src="',
    mermaid_src_attr,
    '" data-mermaid-integrity="',
    opts.bundled_mermaid and BUNDLED_INTEGRITY or "",
    '" data-mermaid-theme="',
    util.escape_html(opts.mermaid_theme or "auto"),
    '" data-doc-path="',
    doc_path_attr,
    '">\n',
    '  <article id="markdown-body" class="markdown-body">',
    opts.body_html or "",
    "</article>\n",
    '  <div class="prelive-controls">\n',
    '    <button id="prelive-theme-toggle" class="prelive-theme-btn" type="button" aria-label="Switch theme">Auto</button>\n',
    '    <div id="prelive-status" class="prelive-status" data-state="reconnecting" aria-live="polite">',
    '<span class="prelive-status-dot"></span><span id="prelive-status-text">Connecting</span></div>\n',
    "  </div>\n",
    "</body>\n",
    "</html>\n",
  })
end

return M

-- vim:ts=2:sts=2:sw=2:et:ai:si:sta:
