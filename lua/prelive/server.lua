local MarkdownService = require("prelive.markdown")
local Watcher = require("prelive.watcher")
local http = require("prelive.core.http")
local log = require("prelive.core.log")
local md_template = require("prelive.markdown.template")
local url_util = require("prelive.core.http.util.url")
local util = require("prelive.util")

local KEEPALIVE_INTERVAL_MS = 15000
local RETRY_INTERVAL_MS = 1000
local DEBOUNCE_MS = 30
local RELOAD_JS_PATH = "/__prelive/reload.js"

local INJECT_POS_CANDIDATES = { "</head>", "</body>" }

-- External CSP-safe live-reload script for static HTML pages (uses EventSource SSE)
local RELOAD_JS_BODY = [==[
(() => {
  "use strict";
  const script = document.currentScript;
  const dirId = script && script.dataset ? script.dataset.dirId : "";
  const initGen = script && script.dataset ? script.dataset.gen || "0" : "0";
  if (!dirId) return;

  let es = null;
  let retryDelay = 500;
  let stopped = false;

  function closeES() {
    if (es) { es.close(); es = null; }
  }

  function connect() {
    if (stopped) return;
    closeES();
    es = new EventSource(`/events/${encodeURIComponent(dirId)}?gen=${encodeURIComponent(initGen)}`);
    es.addEventListener("open", () => { retryDelay = 500; });
    es.addEventListener("reload", () => {
      closeES();
      location.reload();
    });
    es.addEventListener("shutdown", () => {
      stopped = true;
      closeES();
    });
    es.addEventListener("error", () => {
      closeES();
      if (!stopped) {
        const d = retryDelay;
        retryDelay = Math.min(15000, retryDelay * 2);
        setTimeout(connect, d);
      }
    });
  }

  window.addEventListener("pagehide", closeES);
  connect();
})();
]==]

local function safe_close_timer(timer)
  if timer and not timer:is_closing() then
    pcall(function()
      timer:stop()
    end)
    timer:close()
  end
end

--- @class prelive.SseSubscriber
--- @field res prelive.http.Response
--- @field close fun()

--- @class prelive.DirEntry
--- @field dir string
--- @field generation integer
--- @field subscribers table<prelive.SseSubscriber, true>
--- @field debounce_timer? uv.uv_timer_t
--- @field watcher? prelive.Watcher

--- @class prelive.PreLiveServer
--- @field _instance prelive.http.Server | nil
--- @field _dirs table<integer, prelive.DirEntry>
--- @field _next_id integer
--- @field _host string
--- @field _port integer
--- @field _cleanup_autocmd integer | nil
--- @field _keepalive_timer uv.uv_timer_t | nil
--- @field _http_options prelive.Config.Http
--- @field _markdown_options prelive.Config.Markdown
--- @field _security_options prelive.Config.Security
--- @field _watcher_options prelive.Config.Watcher
--- @field _markdown_service prelive.MarkdownService | nil
local PreLiveServer = {}
PreLiveServer.__index = PreLiveServer

--- Create a new prelive.PreLiveServer.
--- Accepts either full `prelive.Config` or legacy `prelive.Config.Http` as `opts`.
--- @param host string
--- @param port integer
--- @param opts table
--- @return prelive.PreLiveServer
function PreLiveServer:new(host, port, opts)
  opts = opts or {}
  local is_full_config = opts.http ~= nil
  local http_opts = is_full_config and opts.http or opts
  local md_opts = (is_full_config and opts.markdown)
    or {
      enabled = true,
      extensions = { "md", "markdown", "mkd" },
      live_buffer_sync = true,
      live_sync_debounce = 80,
      theme = "auto",
      allow_raw_html = "safe",
      allow_remote_images = true,
      sync_scroll = true,
      highlight = true,
      mermaid = { enabled = true, src = nil },
    }
  local sec_opts = (is_full_config and opts.security)
    or {
      allow_remote = false,
      validate_host = true,
      follow_symlinks = false,
    }
  local watch_opts = (is_full_config and opts.watcher)
    or {
      mode = "hybrid",
      polling_interval = 150,
      max_polling_interval = 1000,
      debounce_ms = 50,
    }

  return setmetatable({
    _dirs = {},
    _next_id = 1,
    _instance = nil,
    _host = host,
    _port = port,
    _cleanup_autocmd = nil,
    _keepalive_timer = nil,
    _http_options = http_opts,
    _markdown_options = md_opts,
    _security_options = sec_opts,
    _watcher_options = watch_opts,
    _markdown_service = nil,
  }, self)
end

--- Start the HTTP server, security layer, SSE events endpoint, and Markdown assets.
--- @return boolean success
function PreLiveServer:start_serve()
  if self._instance then
    log.error("Server is already started.")
    return false
  end

  self._cleanup_autocmd = vim.api.nvim_create_autocmd("VimLeavePre", {
    desc = "Close the prelive server on VimLeavePre.",
    callback = function()
      self:close()
    end,
  })

  self._instance = http.Server:new(self._host, self._port, self._http_options)
  self._instance:use_logger()
  self._instance:use_security({
    bind_host = self._host,
    validate_host = self._security_options.validate_host,
    get_port = function()
      return self._instance and self._instance:get_bound_port() or nil
    end,
    default_csp = "frame-ancestors 'none'; object-src 'none'",
  })

  -- Event-driven SSE endpoint (replaces 500ms polling)
  self._instance:get("/events/", function(req, res) --- @async
    self:_handle_events(req, res)
  end)

  -- Built-in CSP-safe static assets for live-reload and Markdown preview
  self._instance:get(RELOAD_JS_PATH, function(_, res) --- @async
    res.headers:set("Content-Type", "application/javascript; charset=utf-8")
    res.headers:set("Cache-Control", "no-cache")
    res:write(RELOAD_JS_BODY)
  end)

  self._instance:get(md_template.CSS_PATH, function(_, res) --- @async
    res.headers:set("Content-Type", "text/css; charset=utf-8")
    res.headers:set("Cache-Control", "public, max-age=3600")
    res:write(md_template.get_css())
  end)

  self._instance:get(md_template.JS_PATH, function(_, res) --- @async
    res.headers:set("Content-Type", "application/javascript; charset=utf-8")
    res.headers:set("Cache-Control", "no-cache")
    res:write(md_template.get_js())
  end)

  -- Serve bundled (or custom local) mermaid.min.js for 100% offline diagram rendering
  local mermaid_cfg = self._markdown_options.mermaid
  if mermaid_cfg and mermaid_cfg.enabled ~= false
    and not (type(mermaid_cfg.src) == "string" and mermaid_cfg.src:match("^https?://")) then
    local custom_path = (type(mermaid_cfg.src) == "string" and mermaid_cfg.src ~= "")
      and vim.fs.normalize(mermaid_cfg.src) or nil
    local cached_custom_js = nil
    local mermaid_etag = '"prelive-mermaid-11.17.2"'
    self._instance:get(md_template.MERMAID_JS_PATH, function(req, res) --- @async
      res.headers:set("ETag", mermaid_etag)
      res.headers:set("Cache-Control", "public, max-age=86400")
      if req.headers:get("If-None-Match") == mermaid_etag then
        res:write_header(http.status.NOT_MODIFIED)
        return
      end

      local js_body
      if custom_path then
        if cached_custom_js == nil then
          local f = io.open(custom_path, "rb")
          if f then
            cached_custom_js = f:read("*a") or false
            f:close()
          else
            cached_custom_js = false
          end
        end
        js_body = cached_custom_js ~= false and cached_custom_js or nil
      else
        js_body = md_template.get_mermaid_js()
      end

      if not js_body then
        res:write_header(http.status.NOT_FOUND)
        return
      end
      res.headers:set("Content-Type", "application/javascript; charset=utf-8")
      res:write(js_body)
    end)
  end

  -- Initialize MarkdownService for live buffer sync & cached rendering
  if self._markdown_options.enabled then
    self._markdown_service = MarkdownService:new({
      markdown = self._markdown_options,
      on_buffer_change = function(abs_path, is_saved)
        for _, entry in pairs(self._dirs) do
          if util.relative_path(abs_path, entry.dir, false) then
            if is_saved and entry.watcher then
              entry.watcher:suppress(abs_path, 300)
            end
            self:notify_update(entry.dir)
          end
        end
      end,
      on_cursor_move = function(abs_path, line)
        for id, entry in pairs(self._dirs) do
          if util.relative_path(abs_path, entry.dir, false) then
            self:_broadcast_cursor(id, line)
          end
        end
      end,
    })
    self._markdown_service:attach_autocmds()
  end

  local success, err = self._instance:start_serve()
  if not success then
    log.error("Failed to start the server: %s", err)
    return false
  end

  -- Single shared keep-alive timer for all SSE subscribers
  self._keepalive_timer = vim.uv.new_timer()
  if self._keepalive_timer then
    self._keepalive_timer:start(KEEPALIVE_INTERVAL_MS, KEEPALIVE_INTERVAL_MS, function()
      self:_send_keepalive()
    end)
  end

  return true
end

--- Add a directory to serve.
--- @param dir string
--- @param watch boolean
--- @return string? url
function PreLiveServer:add_directory(dir, watch)
  if not self._instance then
    log.error("Server is not started.")
    return nil
  end

  dir = util.normalize_dir(dir)
  local directory_id = self:_get_directory_id(dir)
  if directory_id then
    log.info("Already serving %s", dir)
    return self:_get_url(directory_id)
  end

  directory_id = self._next_id
  self._next_id = self._next_id + 1
  self._dirs[directory_id] = {
    dir = dir,
    generation = 0,
    subscribers = {},
    debounce_timer = nil,
    watcher = nil,
  }
  local path = self:_get_serve_path(directory_id)

  -- 1. Watch file changes (register with `path` name so remove_middleware cleans it up!)
  if watch then
    self._instance:use(path, self:_track_changes(dir, path, directory_id), path)
    local watcher = Watcher:new({
      mode = self._watcher_options.mode,
      interval = self._watcher_options.polling_interval,
      max_interval = self._watcher_options.max_polling_interval,
      debounce_ms = self._watcher_options.debounce_ms,
    })
    self._dirs[directory_id].watcher = watcher
    watcher:watch(function(changed_file)
      if self._markdown_service and changed_file then
        self._markdown_service:invalidate(changed_file)
      end
      self:notify_update(dir)
    end)
  end

  -- 2. Markdown preview middleware (upstream of static)
  if self._markdown_options.enabled and self._markdown_service then
    local provider = self._markdown_service:create_provider(function(id)
      return self._dirs[id] and self._dirs[id].generation or 0
    end)
    self._instance:use_markdown(path, dir, {
      provider = provider,
      directory_id = directory_id,
      extensions = self._markdown_options.extensions,
      follow_symlinks = self._security_options.follow_symlinks,
      csp = md_template.build_csp_header({
        allow_remote_images = self._markdown_options.allow_remote_images,
        mermaid_enabled = self._markdown_options.mermaid and self._markdown_options.mermaid.enabled ~= false,
        mermaid_src = self._markdown_options.mermaid and self._markdown_options.mermaid.src or nil,
      }),
    }, path)
  end

  -- 3. Static file middleware
  self._instance:use_static(path, dir, self:_create_prewrite_static(directory_id), path, {
    follow_symlinks = self._security_options.follow_symlinks,
  })

  return self:_get_url(directory_id)
end

--- Explicitly sync an open Neovim buffer into the Markdown service.
--- @param _dir string
--- @param bufnr integer
function PreLiveServer:attach_buffer(_dir, bufnr)
  if self._markdown_service then
    self._markdown_service:sync_buffer(bufnr, false, false)
  end
end

--- Remove a served directory and gracefully disconnect its SSE subscribers.
--- @param dir string
function PreLiveServer:remove_directory(dir)
  dir = util.normalize_dir(dir)
  local directory_id = self:_get_directory_id(dir)
  if not directory_id then
    log.warn("Not serving %s", dir)
    return
  end

  local entry = self._dirs[directory_id]
  self._dirs[directory_id] = nil

  safe_close_timer(entry.debounce_timer)
  if entry.watcher then
    entry.watcher:close()
  end

  -- Notify and close all SSE subscribers for this directory
  local subs = {}
  for sub in pairs(entry.subscribers) do
    subs[#subs + 1] = sub
  end
  for i = 1, #subs do
    subs[i].res:write_sse({ event = "shutdown", data = "closed" })
    subs[i].close()
  end

  local middleware_name = self:_get_serve_path(directory_id)
  if self._instance then
    self._instance:remove_middleware(middleware_name)
  end
end

--- Trigger a debounced event-driven update broadcast to all connected tabs.
--- @param dir string
function PreLiveServer:notify_update(dir)
  dir = util.normalize_dir(dir)
  local directory_id = self:_get_directory_id(dir)
  if not directory_id then
    vim.schedule(function()
      log.warn("Not serving %s", dir)
    end)
    return
  end

  local entry = self._dirs[directory_id]
  if not entry then
    return
  end

  if not entry.debounce_timer or entry.debounce_timer:is_closing() then
    entry.debounce_timer = vim.uv.new_timer()
  end
  if not entry.debounce_timer then
    self:_broadcast_reload(directory_id)
    return
  end

  entry.debounce_timer:stop()
  entry.debounce_timer:start(DEBOUNCE_MS, 0, function()
    self:_broadcast_reload(directory_id)
  end)
end

--- Increment generation and push reload event immediately to all subscribers.
--- Pure Lua/libuv only (safe to call from libuv timer without fast-event errors).
--- @param directory_id integer
function PreLiveServer:_broadcast_reload(directory_id)
  local entry = self._dirs[directory_id]
  if not entry then
    return
  end

  entry.generation = entry.generation + 1
  local gen = entry.generation

  local targets = {}
  for sub in pairs(entry.subscribers) do
    targets[#targets + 1] = sub
  end
  for i = 1, #targets do
    local sub = targets[i]
    sub.res:write_sse({
      id = gen,
      event = "reload",
      data = tostring(gen),
    }, function(err)
      if err then
        sub.close()
      end
    end)
  end
end

--- Push cursor-line sync event to all SSE subscribers of a directory.
--- @param directory_id integer
--- @param line integer
function PreLiveServer:_broadcast_cursor(directory_id, line)
  local entry = self._dirs[directory_id]
  if not entry then
    return
  end
  local payload = string.format('{"line":%d}', line)
  local targets = {}
  for sub in pairs(entry.subscribers) do
    targets[#targets + 1] = sub
  end
  for i = 1, #targets do
    local sub = targets[i]
    sub.res:write_sse({
      event = "cursor",
      data = payload,
    }, function(err)
      if err then
        sub.close()
      end
    end)
  end
end

function PreLiveServer:_send_keepalive()
  for _, entry in pairs(self._dirs) do
    local targets = {}
    for sub in pairs(entry.subscribers) do
      targets[#targets + 1] = sub
    end
    for i = 1, #targets do
      local sub = targets[i]
      sub.res:write_sse({ comment = "keep-alive" }, function(err)
        if err then
          sub.close()
        end
      end)
    end
  end
end

--- Get a list of directories being served.
--- @return { dir: string, url: string }[]
function PreLiveServer:get_served_directories()
  local result = {}
  for id, v in pairs(self._dirs) do
    result[#result + 1] = { dir = v.dir, url = self:_get_url(id) }
  end
  return result
end

--- Close the server and release all timers, watchers, SSE streams, and autocmds.
function PreLiveServer:close()
  safe_close_timer(self._keepalive_timer)
  self._keepalive_timer = nil

  local dirs = {}
  for _, v in pairs(self._dirs) do
    dirs[#dirs + 1] = v.dir
  end
  for i = 1, #dirs do
    self:remove_directory(dirs[i])
  end

  if self._markdown_service then
    self._markdown_service:close()
    self._markdown_service = nil
  end

  self._dirs = {}
  self._next_id = 1
  if self._instance then
    self._instance:close()
    self._instance = nil
  end

  if self._cleanup_autocmd then
    pcall(vim.api.nvim_del_autocmd, self._cleanup_autocmd)
    self._cleanup_autocmd = nil
  end
end

--- @async
--- Handle `/events/{id}` SSE endpoint.
--- @param req prelive.http.Request
--- @param res prelive.http.Response
function PreLiveServer:_handle_events(req, res)
  local m = req.path:match("^/events/(%d+)$")
  local id = m and tonumber(m) or nil
  local entry = id and self._dirs[id] or nil
  if not entry then
    res:write_header(http.status.NOT_FOUND)
    return
  end

  local err = res:start_sse()
  if err then
    res:end_stream()
    return
  end

  local socket = res:get_socket()
  local sub --- @type prelive.SseSubscriber
  local closed = false

  local function cleanup()
    if closed then
      return
    end
    closed = true
    entry.subscribers[sub] = nil
    if not socket:is_closing() then
      pcall(function()
        socket:read_stop()
      end)
    end
    res:end_stream()
  end

  sub = { res = res, close = cleanup }
  entry.subscribers[sub] = true
  self._instance:set_connection_close_hook(socket, cleanup)

  -- Passive read_start detects client FIN/disconnect immediately
  if not socket:is_closing() then
    pcall(function()
      socket:read_start(function(rerr, chunk)
        if rerr or not chunk then
          cleanup()
        end
      end)
    end)
  end

  -- Send initial retry hint + catch-up reload if client missed a generation
  local params = url_util.parse_query(req.query)
  local client_gen = tonumber(req.headers:get("Last-Event-Id")) or tonumber(params.gen)
  if client_gen and client_gen < entry.generation then
    res:write_sse({
      retry = RETRY_INTERVAL_MS,
      id = entry.generation,
      event = "reload",
      data = tostring(entry.generation),
    }, function(werr)
      if werr then
        cleanup()
      end
    end)
  else
    res:write_sse({
      retry = RETRY_INTERVAL_MS,
      comment = "connected",
    }, function(werr)
      if werr then
        cleanup()
      end
    end)
  end
end

--- Get the directory id.
--- @param dir string
--- @return integer?
function PreLiveServer:_get_directory_id(dir)
  dir = util.normalize_dir(dir)
  for id, v in pairs(self._dirs) do
    if v.dir == dir then
      return id
    end
  end
  return nil
end

--- Create a prewrite hook function for static HTML files (injects external CSP-safe reload script).
--- @param id integer
--- @return prelive.http.middleware.static_prewrite
function PreLiveServer:_create_prewrite_static(id)
  return function(res, _, body)
    local ct = res.headers:get("Content-Type") or ""
    if not vim.startswith(ct, "text/html") then
      return body
    end

    local gen = self._dirs[id] and self._dirs[id].generation or 0
    local inject_tag =
      string.format('<script src="%s" data-dir-id="%d" data-gen="%d" defer></script>', RELOAD_JS_PATH, id, gen)

    for i = 1, #INJECT_POS_CANDIDATES do
      local start = body:find(INJECT_POS_CANDIDATES[i], 1, true)
      if start then
        res.headers:set("Content-Length", tostring(#body + #inject_tag))
        return body:sub(1, start - 1) .. inject_tag .. body:sub(start)
      end
    end

    return body
  end
end

--- Create middleware to track accessed files in the directory safely.
--- @param dir string
--- @param path string
--- @param directory_id integer
--- @return prelive.http.MiddlewareHandler
function PreLiveServer:_track_changes(dir, path, directory_id)
  local track_status = {
    [http.status.OK] = true,
    [http.status.NOT_FOUND] = true,
    [http.status.NOT_MODIFIED] = true,
  }
  --- @async
  return function(req, res, donext)
    donext(req, res)

    local status_code = res:get_status()
    if track_status[status_code] then
      local entry = self._dirs[directory_id]
      if entry and entry.watcher then
        local file = req._resolved_file
        if not file and vim.startswith(req.path, path) then
          local rel = "/" .. req.path:sub(#path + 1)
          local candidate = util.normalize_dir(vim.fs.joinpath(dir, rel))
          if util.relative_path(candidate, dir, false) then
            file = candidate
          end
        end
        if file and util.relative_path(file, dir, false) then
          entry.watcher:add_watch_file(file)
        end
      end
    end
  end
end

function PreLiveServer:_get_serve_path(id)
  return string.format("/static/%s/", id)
end

function PreLiveServer:_get_url(id)
  return string.format("http://%s:%d%s", self._host, self._instance:get_bound_port(), self:_get_serve_path(id))
end

return PreLiveServer

-- vim:ts=2:sts=2:sw=2:et:ai:si:sta:
