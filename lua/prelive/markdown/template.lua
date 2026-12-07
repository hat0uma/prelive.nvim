local util = require("prelive.util")

--- Markdown preview HTML shell and asset loader (CSS/JS stored in `assets/markdown/`).
--- @class prelive.markdown.Template
local M = {}

M.CSS_PATH = "/__prelive/md.css"
M.JS_PATH = "/__prelive/md.js"
M.MERMAID_JS_PATH = "/__prelive/mermaid.min.js"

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

local function load_asset(rel_path)
  local full_path = PLUGIN_ROOT .. "/" .. rel_path
  local f, err = io.open(full_path, "rb")
  if not f then
    error(string.format("prelive: failed to load asset '%s': %s", full_path, tostring(err)))
  end
  local content = f:read("*a")
  f:close()
  return content or ""
end

local CSS = load_asset("assets/markdown/style.css")
local JS = load_asset("assets/markdown/client.js")
local MERMAID_JS = nil

--- Return filesystem path to the bundled offline Mermaid library.
--- @return string
function M.get_bundled_mermaid_path()
  return PLUGIN_ROOT .. "/assets/markdown/vendor/mermaid.min.js"
end

--- Lazily load and cache bundled Mermaid JS (avoids startup memory cost until requested).
--- @return string?
function M.get_mermaid_js()
  if MERMAID_JS ~= nil then
    return MERMAID_JS ~= false and MERMAID_JS or nil
  end
  local f = io.open(M.get_bundled_mermaid_path(), "rb")
  if not f then
    MERMAID_JS = false
    return nil
  end
  MERMAID_JS = f:read("*a") or false
  f:close()
  return MERMAID_JS ~= false and MERMAID_JS or nil
end

--- Extract `scheme://host[:port]` origin from an https:// URL for CSP allowlisting.
--- @param url? string
--- @return string?
local function extract_https_origin(url)
  if type(url) ~= "string" then
    return nil
  end
  return url:match("^(https://[^/%?#]+)")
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
    local origin = extract_https_origin(opts.mermaid_src)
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
--- @param opts { title: string, body_html: string, events_url: string, fragment_url: string, etag?: string, theme?: string, sync_scroll?: boolean }
--- @return string
function M.render_page(opts)
  local title = util.escape_html(opts.title or "Markdown Preview")
  local theme_attr = (opts.theme == "light" or opts.theme == "dark") and (' data-theme="' .. opts.theme .. '"') or ""
  local events_url = util.escape_html(opts.events_url or "")
  local fragment_url = util.escape_html(opts.fragment_url or "")
  local etag = util.escape_html(opts.etag or "")
  local sync_scroll = opts.sync_scroll == false and "false" or "true"
  local mermaid_tag = ""
  local mermaid_attr = "false"
  if opts.mermaid_src and opts.mermaid_src ~= "" then
    mermaid_tag = '  <script src="' .. util.escape_html(opts.mermaid_src) .. '" defer></script>\n'
    mermaid_attr = "true"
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
    '  <link rel="stylesheet" href="',
    M.CSS_PATH,
    '">\n',
    mermaid_tag,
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
    '" data-mermaid="',
    mermaid_attr,
    '">\n',
    '  <article id="markdown-body" class="markdown-body">\n',
    opts.body_html or "",
    "\n  </article>\n",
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
