local util = require("prelive.util")

--- Markdown preview HTML shell and asset loader (CSS/JS stored in `assets/markdown/`).
--- @class prelive.markdown.Template
local M = {}

M.CSS_PATH = "/__prelive/md.css"
M.JS_PATH = "/__prelive/md.js"

--- Resolve plugin root directory from this module's path and read an asset once at load time.
--- Eager loading keeps `get_css()` / `get_js()` O(1) and fast-event-loop safe.
--- @param rel_path string
--- @return string
local function load_asset(rel_path)
  local source = debug.getinfo(1, "S").source
  local this_file = source:sub(1, 1) == "@" and source:sub(2) or source
  local norm = this_file:gsub("\\", "/")
  local root = norm:match("^(.*)/lua/prelive/markdown/template%.lua$") or "."
  local full_path = root .. "/" .. rel_path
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

--- Build a strict Content-Security-Policy header for Markdown preview pages.
--- External CSS/JS assets allow `script-src 'self'; style-src 'self'` without `unsafe-inline` or `unsafe-eval`.
--- @param opts? { allow_remote_images?: boolean }
--- @return string
function M.build_csp_header(opts)
  opts = opts or {}
  local img_src = opts.allow_remote_images == false and "'self' data:" or "'self' data: https:"
  return table.concat({
    "default-src 'none'",
    "script-src 'self'",
    "style-src 'self'",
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
