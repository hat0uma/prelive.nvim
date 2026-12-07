local MarkdownService = require("prelive.markdown")
local Watcher = require("prelive.watcher")
local http = require("prelive.core.http")
local log = require("prelive.core.log")
local md_parser = require("prelive.markdown.parser")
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
  const dataset = script && script.dataset ? script.dataset : {};
  const dirId = dataset.dirId || "";
  let currentGen = dataset.gen || "0";
  const reloadMode = dataset.reloadMode === "morph" ? "morph" : "full";
  const morphSelector = dataset.morphSelector || "body";
  if (!dirId) return;

  let es = null;
  let retryDelay = 500;
  let retryTimerId = 0;
  let stopped = false;
  let isFetching = false;
  let pendingUpdate = false;
  let rafApplyId = 0;

  function closeES() {
    if (retryTimerId) { clearTimeout(retryTimerId); retryTimerId = 0; }
    if (es) { es.close(); es = null; }
  }

  function fallbackReload() {
    closeES();
    location.reload();
  }

  function syncAttributes(oldEl, newEl) {
    for (let i = oldEl.attributes.length - 1; i >= 0; i--) {
      const name = oldEl.attributes[i].name;
      if (name === "open" && oldEl.tagName === "DETAILS") continue;
      if (!newEl.hasAttribute(name)) oldEl.removeAttribute(name);
    }
    for (let i = 0; i < newEl.attributes.length; i++) {
      const { name, value } = newEl.attributes[i];
      if (oldEl.getAttribute(name) !== value) oldEl.setAttribute(name, value);
    }
  }

  function isStatefulFormEl(el) {
    return el.tagName === "INPUT" || el.tagName === "TEXTAREA" || el.tagName === "SELECT";
  }

  function sameFormIdentity(a, b) {
    return (a.getAttribute("id") || "") === (b.getAttribute("id") || "") &&
      (a.getAttribute("name") || "") === (b.getAttribute("name") || "") &&
      (a.getAttribute("type") || "") === (b.getAttribute("type") || "");
  }

  function morphNode(oldNode, newNode) {
    if (oldNode.nodeType !== newNode.nodeType ||
        (oldNode.nodeType === Node.ELEMENT_NODE && oldNode.tagName !== newNode.tagName)) {
      oldNode.replaceWith(newNode.cloneNode(true));
      return;
    }
    if (oldNode.nodeType === Node.TEXT_NODE || oldNode.nodeType === Node.COMMENT_NODE) {
      if (oldNode.nodeValue !== newNode.nodeValue) oldNode.nodeValue = newNode.nodeValue;
      return;
    }
    if (oldNode.nodeType !== Node.ELEMENT_NODE) return;
    if (isStatefulFormEl(oldNode) && !sameFormIdentity(oldNode, newNode)) {
      oldNode.replaceWith(newNode.cloneNode(true));
      return;
    }
    if (oldNode.isEqualNode(newNode)) return;

    const keepScroll = oldNode.tagName === "PRE" || oldNode.tagName === "TABLE";
    const prevScrollLeft = keepScroll ? oldNode.scrollLeft : 0;
    const prevScrollTop = keepScroll ? oldNode.scrollTop : 0;
    syncAttributes(oldNode, newNode);
    morphChildren(oldNode, newNode);
    if (keepScroll) {
      if (prevScrollLeft > 0) oldNode.scrollLeft = prevScrollLeft;
      if (prevScrollTop > 0) oldNode.scrollTop = prevScrollTop;
    }
  }

  function morphChildren(oldParent, newParent) {
    const oldNodes = Array.from(oldParent.childNodes);
    const newNodes = Array.from(newParent.childNodes);
    const oldById = new Map();
    for (let i = 0; i < oldNodes.length; i++) {
      const n = oldNodes[i];
      if (n.nodeType === Node.ELEMENT_NODE) {
        const id = n.getAttribute("id");
        if (id && !oldById.has(id)) oldById.set(id, n);
      }
    }

    const used = new Set();
    let oldIdx = 0;
    for (let i = 0; i < newNodes.length; i++) {
      const nextNode = newNodes[i];
      let matched = null;
      if (nextNode.nodeType === Node.ELEMENT_NODE) {
        const id = nextNode.getAttribute("id");
        if (id && oldById.has(id)) {
          const keyed = oldById.get(id);
          if (!used.has(keyed)) matched = keyed;
        }
      }
      if (!matched) {
        while (oldIdx < oldNodes.length && used.has(oldNodes[oldIdx])) oldIdx++;
        if (oldIdx < oldNodes.length) {
          const cand = oldNodes[oldIdx];
          const candId = cand.nodeType === Node.ELEMENT_NODE ? cand.getAttribute("id") : null;
          const nextId = nextNode.nodeType === Node.ELEMENT_NODE ? nextNode.getAttribute("id") : null;
          if (!candId || candId === nextId) {
            matched = cand;
            oldIdx++;
          }
        }
      }

      const refNode = oldParent.childNodes[i] || null;
      if (matched) {
        used.add(matched);
        if (matched !== refNode) oldParent.insertBefore(matched, refNode);
        morphNode(matched, nextNode);
      } else {
        oldParent.insertBefore(nextNode.cloneNode(true), refNode);
      }
    }

    for (let i = 0; i < oldNodes.length; i++) {
      if (!used.has(oldNodes[i]) && oldNodes[i].parentNode === oldParent) {
        oldNodes[i].remove();
      }
    }
  }

  function scrollToAnchor(anchor) {
    if (typeof anchor !== "string" || !anchor) return;
    const id = anchor.charAt(0) === "#" ? anchor.slice(1) : anchor;
    if (!id) return;
    const el = document.getElementById(id);
    if (el && typeof el.scrollIntoView === "function") {
      el.scrollIntoView({ behavior: "smooth", block: "center" });
    }
  }

  async function fetchAndMorph() {
    if (isFetching) { pendingUpdate = true; return; }
    isFetching = true;
    pendingUpdate = false;

    try {
      const res = await fetch(location.href, {
        method: "GET",
        cache: "no-store",
        headers: { Accept: "text/html" },
      });
      if (!res.ok) {
        fallbackReload();
        return;
      }
      const html = await res.text();
      const doc = new DOMParser().parseFromString(html, "text/html");
      // Compare <head> styles, stylesheets (with media/integrity), and scripts so <head>
      // changes fall back to a full reload without extra network fetches.
      // Limitation: content edits to external CSS/JS files with unchanged URLs are not
      // detected in morph mode; use reload_mode = "full" when editing external CSS/JS.
      const headAssetSig = (d) => {
        if (!d || !d.head) return "";
        const parts = [];
        const nodes = d.head.querySelectorAll('link[rel~="stylesheet"], script, style');
        for (let i = 0; i < nodes.length; i++) {
          const el = nodes[i];
          if (el.tagName === "STYLE") {
            parts.push("S:" + (el.getAttribute("media") || "") + ":" + (el.textContent || ""));
          } else if (el.tagName === "LINK") {
            parts.push("L:" + (el.getAttribute("href") || "") + "|" + (el.getAttribute("media") || "") + "|" + (el.getAttribute("integrity") || ""));
          } else if (el.hasAttribute("src")) {
            parts.push("J:" + (el.getAttribute("src") || "") + "|" + (el.getAttribute("type") || "") + "|" + (el.getAttribute("integrity") || ""));
          } else {
            parts.push("I:" + (el.getAttribute("type") || "") + ":" + (el.textContent || ""));
          }
        }
        return parts.join("\n");
      };
      if (headAssetSig(document) !== headAssetSig(doc)) {
        fallbackReload();
        return;
      }
      const currentTarget = document.querySelector(morphSelector);
      const nextTarget = doc.querySelector(morphSelector);
      if (!currentTarget || !nextTarget) {
        fallbackReload();
        return;
      }

      const nextScript = doc.querySelector('script[src="/__prelive/reload.js"]');
      const nextGen = nextScript && nextScript.dataset && nextScript.dataset.gen ? nextScript.dataset.gen : null;

      const applyMorph = () => {
        rafApplyId = 0;
        const prevWindowX = window.scrollX;
        const prevWindowY = window.scrollY;
        const prevTargetX = currentTarget.scrollLeft;
        const prevTargetY = currentTarget.scrollTop;

        if (doc.title && doc.title !== document.title) {
          document.title = doc.title;
        }
        syncAttributes(currentTarget, nextTarget);
        morphChildren(currentTarget, nextTarget);
        if (nextGen) currentGen = nextGen;

        currentTarget.scrollLeft = prevTargetX;
        currentTarget.scrollTop = prevTargetY;
        window.scrollTo(prevWindowX, prevWindowY);
      };

      if (typeof requestAnimationFrame === "function") {
        if (rafApplyId) cancelAnimationFrame(rafApplyId);
        rafApplyId = requestAnimationFrame(applyMorph);
      } else {
        applyMorph();
      }
    } catch (_err) {
      fallbackReload();
      return;
    } finally {
      isFetching = false;
      if (pendingUpdate) fetchAndMorph();
    }
  }

  function handleNavigate(ev) {
    try {
      const payload = JSON.parse(ev.data || "{}");
      if (!payload || typeof payload.path !== "string") return;
      const base = `/static/${encodeURIComponent(dirId)}/`;
      const normPath = payload.path.replace(/^\/+/, "");
      if (normPath.includes("\\") || normPath.split("/").includes("..")) return;
      const anchor = typeof payload.anchor === "string" ? payload.anchor.replace(/^#/, "") : "";
      const curRel = location.pathname.startsWith(base) ? location.pathname.slice(base.length) : null;
      let samePath = curRel === normPath;
      if (!samePath && curRel !== null) {
        try {
          samePath = decodeURIComponent(curRel) === decodeURIComponent(normPath);
        } catch (_decodeErr) {}
      }
      if (samePath) {
        if (anchor) scrollToAnchor(anchor);
        return;
      }
      const targetUrl = new URL(base + normPath + (anchor ? "#" + anchor : ""), location.origin);
      if (targetUrl.origin !== location.origin || !targetUrl.pathname.startsWith(base)) return;
      closeES();
      location.replace(targetUrl.pathname + targetUrl.search + targetUrl.hash);
    } catch (_err) {}
  }

  function handleAnchor(ev) {
    try {
      const payload = JSON.parse(ev.data || "{}");
      if (payload && typeof payload.anchor === "string") {
        scrollToAnchor(payload.anchor);
      }
    } catch (_err) {}
  }

  function connect() {
    if (stopped || document.hidden) return;
    closeES();
    es = new EventSource(`/events/${encodeURIComponent(dirId)}?gen=${encodeURIComponent(currentGen)}`);
    es.addEventListener("open", () => { retryDelay = 500; });
    es.addEventListener("reload", (ev) => {
      const nextGen = (ev && (ev.lastEventId || ev.data)) || "";
      if (nextGen) currentGen = String(nextGen);
      if (reloadMode === "morph") {
        fetchAndMorph();
      } else {
        fallbackReload();
      }
    });
    es.addEventListener("navigate", handleNavigate);
    es.addEventListener("anchor", handleAnchor);
    es.addEventListener("shutdown", () => {
      stopped = true;
      closeES();
    });
    es.addEventListener("error", () => {
      closeES();
      if (!stopped && !document.hidden) {
        const d = retryDelay;
        retryDelay = Math.min(15000, retryDelay * 2);
        retryTimerId = setTimeout(() => { retryTimerId = 0; connect(); }, d);
      }
    });
  }

  window.addEventListener("pagehide", closeES);
  window.addEventListener("pageshow", (ev) => {
    if (ev && ev.persisted && !stopped) {
      retryDelay = 500;
      connect();
    }
  });
  document.addEventListener("visibilitychange", () => {
    if (document.hidden) {
      closeES();
    } else if (!stopped && !es) {
      retryDelay = 500;
      connect();
    }
  });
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

--- Build per-directory Content-Security-Policy header based on directory security options.
--- @param sec? prelive.DirSecurityOpts
--- @return string
local function build_dir_csp(sec)
  local frame_ancestors = (sec and sec.allow_same_origin_frame) and "'self'" or "'none'"
  local object_src = (sec and sec.allow_svg_object) and "'self'" or "'none'"
  return string.format("frame-ancestors %s; object-src %s", frame_ancestors, object_src)
end

--- @class prelive.DirOpts
--- @field reload_mode? "full" | "morph" `"morph"` patches DOM in place without detecting content edits to external CSS/JS with unchanged URLs; use `"full"` when editing external CSS/JS.
--- @field morph_selector? string
--- @field security? prelive.DirSecurityOpts

local function etag_matches(if_none_match, etag)
  if not if_none_match or not etag then
    return false
  end
  if if_none_match == "*" then
    return true
  end
  local target = etag:gsub("^W/", "")
  for token in if_none_match:gmatch("[^,]+") do
    local cleaned = token:match("^%s*(.-)%s*$"):gsub("^W/", "")
    if cleaned == target then
      return true
    end
  end
  return false
end

--- @async Read a file from disk asynchronously via libuv.
--- @param filepath string
--- @return string? content
--- @return uv.fs_stat.result? stat
local function read_file_async_uv(filepath)
  local thread = coroutine.running()
  vim.uv.fs_open(filepath, "r", 438, function(_, fd)
    coroutine.resume(thread, fd)
  end)
  local fd = coroutine.yield() --- @type integer?
  if type(fd) ~= "number" then
    return nil, nil
  end

  vim.uv.fs_fstat(fd, function(_, stat)
    coroutine.resume(thread, stat)
  end)
  local stat = coroutine.yield() --- @type uv.fs_stat.result?
  if not stat or stat.type ~= "file" then
    vim.uv.fs_close(fd, function() end)
    return nil, nil
  end

  local chunks = {}
  local offset = 0
  while offset < stat.size do
    local to_read = math.min(65536, stat.size - offset)
    vim.uv.fs_read(fd, to_read, offset, function(err, data)
      coroutine.resume(thread, data, err)
    end)
    local data, err = coroutine.yield()
    if err or not data then
      vim.uv.fs_close(fd, function() end)
      return nil, nil
    end
    if #data == 0 then
      break
    end
    chunks[#chunks + 1] = data
    offset = offset + #data
  end
  vim.uv.fs_close(fd, function() end)
  return #chunks == 1 and chunks[1] or table.concat(chunks), stat
end

--- @class prelive.DirEntry
--- @field dir string
--- @field serve_dir string
--- @field root_rev integer
--- @field generation integer
--- @field subscribers table<prelive.SseSubscriber, true>
--- @field debounce_timer? uv.uv_timer_t
--- @field watcher? prelive.Watcher
--- @field reload_mode "full" | "morph"
--- @field morph_selector string
--- @field security prelive.DirSecurityOpts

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

  local function register_get_and_head(route_path, handler)
    self._instance:get(route_path, handler)
    self._instance:head(route_path, handler)
  end

  local function send_asset(req, res, content_type, cache_control, body, etag)
    if etag then
      res.headers:set("ETag", etag)
      if etag_matches(req.headers:get("If-None-Match"), etag) then
        res.headers:set("Cache-Control", cache_control)
        res:write_header(http.status.NOT_MODIFIED)
        return
      end
    end
    res.headers:set("Content-Type", content_type)
    res.headers:set("Cache-Control", cache_control)
    res.headers:set("Content-Length", tostring(#body))
    if req.method == "HEAD" then
      res:write_header(http.status.OK)
    else
      res:write(body)
    end
  end

  -- Built-in CSP-safe static assets for live-reload and Markdown preview
  register_get_and_head(RELOAD_JS_PATH, function(req, res) --- @async
    send_asset(req, res, "application/javascript; charset=utf-8", "no-cache", RELOAD_JS_BODY)
  end)

  register_get_and_head(md_template.CSS_PATH, function(req, res) --- @async
    send_asset(req, res, "text/css; charset=utf-8", "no-cache", md_template.get_css())
  end)

  register_get_and_head(md_template.JS_PATH, function(req, res) --- @async
    send_asset(req, res, "application/javascript; charset=utf-8", "no-cache", md_template.get_js())
  end)

  -- Serve bundled (or custom local) mermaid.min.js for 100% offline diagram rendering
  local mermaid_cfg = self._markdown_options.mermaid
  local is_https_mermaid = mermaid_cfg and md_template.extract_https_origin(mermaid_cfg.src) ~= nil
  if mermaid_cfg and mermaid_cfg.enabled ~= false and not is_https_mermaid then
    local custom_path = nil
    if type(mermaid_cfg.src) == "string" and mermaid_cfg.src ~= "" then
      if not mermaid_cfg.src:match("^[%a][%w%+%-%.]*://") and not mermaid_cfg.src:match("^https://") then
        custom_path = util.normalize_dir(vim.fn.fnamemodify(mermaid_cfg.src, ":p"))
      end
    end
    local cached_custom_fp = nil
    local cached_custom_js = nil
    local bundled_etag = '"prelive-mermaid-11.17.2"'

    register_get_and_head(md_template.MERMAID_JS_PATH, function(req, res) --- @async
      if custom_path then
        local thread = coroutine.running()
        vim.uv.fs_stat(custom_path, function(_, st)
          coroutine.resume(thread, st)
        end)
        local stat = coroutine.yield() --- @type uv.fs_stat.result?
        if not stat or stat.type ~= "file" then
          res:write_header(http.status.NOT_FOUND)
          return
        end
        local sec = stat.mtime and stat.mtime.sec or 0
        local nsec = stat.mtime and stat.mtime.nsec or 0
        local custom_etag = string.format('"%x-%x-%x"', stat.size, sec, nsec)
        if etag_matches(req.headers:get("If-None-Match"), custom_etag) then
          res.headers:set("ETag", custom_etag)
          res.headers:set("Cache-Control", "no-cache")
          res:write_header(http.status.NOT_MODIFIED)
          return
        end
        if req.method == "HEAD" then
          res.headers:set("ETag", custom_etag)
          res.headers:set("Cache-Control", "no-cache")
          res.headers:set("Content-Type", "application/javascript; charset=utf-8")
          res.headers:set("Content-Length", tostring(stat.size))
          res:write_header(http.status.OK)
          return
        end
        if cached_custom_fp ~= custom_etag or not cached_custom_js then
          local body, fstat = read_file_async_uv(custom_path)
          if not body or not fstat then
            res:write_header(http.status.NOT_FOUND)
            return
          end
          local fsec = fstat.mtime and fstat.mtime.sec or 0
          local fnsec = fstat.mtime and fstat.mtime.nsec or 0
          custom_etag = string.format('"%x-%x-%x"', fstat.size, fsec, fnsec)
          cached_custom_js = body
          cached_custom_fp = custom_etag
        end
        send_asset(req, res, "application/javascript; charset=utf-8", "no-cache", cached_custom_js, custom_etag)
        return
      end

      if etag_matches(req.headers:get("If-None-Match"), bundled_etag) then
        res.headers:set("ETag", bundled_etag)
        res.headers:set("Cache-Control", "public, max-age=86400")
        res:write_header(http.status.NOT_MODIFIED)
        return
      end

      local js_body = md_template.get_mermaid_js()
      if not js_body then
        res:write_header(http.status.NOT_FOUND)
        return
      end
      send_asset(req, res, "application/javascript; charset=utf-8", "public, max-age=86400", js_body, bundled_etag)
    end)
  end

  -- Initialize MarkdownService for live buffer sync & cached rendering
  if self._markdown_options.enabled then
    self._markdown_service = MarkdownService:new({
      markdown = self._markdown_options,
      on_buffer_change = function(abs_path, is_saved)
        for _, entry in pairs(self._dirs) do
          local active_dir = entry.serve_dir or entry.dir
          if util.relative_path(abs_path, active_dir, false) then
            if is_saved and entry.watcher then
              entry.watcher:suppress(abs_path, 300)
            end
            self:notify_update(entry.dir)
          end
        end
      end,
      on_cursor_move = function(abs_path, line)
        for id, entry in pairs(self._dirs) do
          local active_dir = entry.serve_dir or entry.dir
          local rel = util.relative_path(abs_path, active_dir, false)
          if rel then
            self:_broadcast_cursor(id, line, rel)
          end
        end
      end,
    })
    self._markdown_service:attach_autocmds()
  end

  local call_ok, success, err = pcall(self._instance.start_serve, self._instance)
  if not call_ok or not success then
    log.error("Failed to start the server: %s", call_ok and err or tostring(success))
    self:close()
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
--- @param dir_opts? prelive.DirOpts
--- @return string? url
function PreLiveServer:add_directory(dir, watch, dir_opts)
  if not self._instance then
    log.error("Server is not started.")
    return nil
  end

  util.validate("dir_opts", dir_opts, "table", true, "prelive.DirOpts")

  dir = util.normalize_dir(dir)
  local directory_id = self:_get_directory_id(dir)
  if directory_id then
    if dir_opts then
      local entry = self._dirs[directory_id]
      if dir_opts.reload_mode == "morph" or dir_opts.reload_mode == "full" then
        entry.reload_mode = dir_opts.reload_mode
      end
      if type(dir_opts.morph_selector) == "string" and dir_opts.morph_selector ~= "" then
        entry.morph_selector = dir_opts.morph_selector
      end
      if type(dir_opts.security) == "table" then
        entry.security = vim.deepcopy(dir_opts.security)
      end
    end
    log.info("Already serving %s", dir)
    return self:_get_url(directory_id)
  end

  local opts = dir_opts or {}
  local reload_mode = opts.reload_mode == "morph" and "morph" or "full"
  local morph_selector = (type(opts.morph_selector) == "string" and opts.morph_selector ~= "") and opts.morph_selector
    or "body"
  local security = type(opts.security) == "table" and vim.deepcopy(opts.security) or {}

  directory_id = self._next_id
  self._next_id = self._next_id + 1
  self._dirs[directory_id] = {
    dir = dir,
    serve_dir = dir,
    root_rev = 0,
    generation = 0,
    subscribers = {},
    debounce_timer = nil,
    watcher = nil,
    reload_mode = reload_mode,
    morph_selector = morph_selector,
    security = security,
  }
  local path = self:_get_serve_path(directory_id)
  local function get_serve_dir()
    local entry = self._dirs[directory_id]
    return entry and entry.serve_dir or dir
  end

  -- 1. Capture per-request root snapshot and watch accessed files (register with `path` name for cleanup)
  self._instance:use(path, self:_track_changes(dir, path, directory_id), path)
  if watch then
    local watcher = Watcher:new({
      mode = self._watcher_options.mode,
      interval = self._watcher_options.polling_interval,
      max_interval = self._watcher_options.max_polling_interval,
      debounce_ms = self._watcher_options.debounce_ms,
    })
    self._dirs[directory_id].watcher = watcher
    watcher:watch(function(changed_file, changed_files)
      if self._markdown_service then
        if type(changed_files) == "table" and #changed_files > 0 then
          for i = 1, #changed_files do
            self._markdown_service:invalidate(changed_files[i])
          end
        elseif changed_file then
          self._markdown_service:invalidate(changed_file)
        end
      end
      self:notify_update(dir)
    end)
  end

  -- 2. Markdown preview middleware (upstream of static)
  if self._markdown_options.enabled and self._markdown_service then
    local provider = self._markdown_service:create_provider(function(id)
      return self._dirs[id] and self._dirs[id].generation or 0
    end)
    self._instance:use_markdown(path, get_serve_dir, {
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

  -- 3. Per-directory security header overrides for static responses
  self._instance:use(path, self:_apply_dir_security(directory_id), path)

  -- 4. Static file middleware (dynamically reads request-scoped entry.serve_dir & ETag salt)
  self._instance:use_static(path, get_serve_dir, self:_create_prewrite_static(directory_id), path, {
    follow_symlinks = self._security_options.follow_symlinks,
    prewrite_html_only = true,
    get_etag_salt = function(req, _, mime_type)
      local entry = self._dirs[directory_id]
      local rev = req._root_rev or (entry and entry.root_rev or 0)
      if vim.startswith(mime_type, "text/html") then
        local gen = entry and entry.generation or 0
        local mode = entry and entry.reload_mode or "full"
        local sel = entry and entry.morph_selector or "body"
        return string.format("r%d-g%d-%s-%s", rev, gen, mode, md_parser.hash(sel))
      end
      if rev > 0 then
        return string.format("r%d", rev)
      end
      return nil
    end,
  })

  return self:_get_url(directory_id)
end

--- Atomically replace the serving root directory for an already-registered key directory.
--- @param key_dir string
--- @param new_serve_dir string
--- @param opts? { reload?: boolean }
--- @return boolean ok
function PreLiveServer:set_root(key_dir, new_serve_dir, opts)
  util.validate("key_dir", key_dir, "string", false)
  util.validate("new_serve_dir", new_serve_dir, "string", false)
  util.validate("opts", opts, "table", true)

  key_dir = util.normalize_dir(key_dir)
  local directory_id = self:_get_directory_id(key_dir)
  if not directory_id then
    log.warn("Not serving %s", key_dir)
    return false
  end

  local real_new_dir, err = util.resolve_dir(new_serve_dir)
  if not real_new_dir then
    log.error("%s", err)
    return false
  end

  local entry = self._dirs[directory_id]
  local normalized_new = util.normalize_dir(real_new_dir)
  if entry.serve_dir ~= normalized_new then
    entry.serve_dir = normalized_new
    entry.root_rev = (entry.root_rev or 0) + 1
    if entry.watcher and entry.watcher.clear then
      entry.watcher:clear()
    end
  end

  if opts and opts.reload then
    self:notify_update(key_dir)
  end
  return true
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

--- Broadcast a custom SSE event to all connected clients of a served directory.
--- @param dir string
--- @param event string
--- @param data? string | table
--- @return boolean ok
function PreLiveServer:broadcast(dir, event, data)
  util.validate("dir", dir, "string", false)
  util.validate("event", event, "string", false)

  dir = util.normalize_dir(dir)
  local directory_id = self:_get_directory_id(dir)
  if not directory_id then
    vim.schedule(function()
      log.warn("Not serving %s", dir)
    end)
    return false
  end

  return self:_broadcast_event(directory_id, event, data)
end

--- Push an SSE event to all subscribers of a directory.
--- @param directory_id integer
--- @param event string
--- @param data? string | table
--- @return boolean ok
function PreLiveServer:_broadcast_event(directory_id, event, data)
  local entry = self._dirs[directory_id]
  if not entry then
    return false
  end

  local payload
  if type(data) == "table" then
    payload = vim.json.encode(data)
  elseif data == nil then
    payload = ""
  else
    payload = tostring(data)
  end

  local targets = {}
  for sub in pairs(entry.subscribers) do
    targets[#targets + 1] = sub
  end
  for i = 1, #targets do
    local sub = targets[i]
    sub.res:write_sse({
      event = event,
      data = payload,
    }, function(err)
      if err then
        sub.close()
      end
    end)
  end
  return true
end

--- Push cursor-line sync event to all SSE subscribers of a directory.
--- @param directory_id integer
--- @param line integer
--- @param doc_path? string
function PreLiveServer:_broadcast_cursor(directory_id, line, doc_path)
  local payload = doc_path and { line = line, doc = doc_path } or { line = line }
  self:_broadcast_event(directory_id, "cursor", payload)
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
  if err or self._dirs[id] ~= entry or not self._instance then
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

--- Create middleware to apply per-directory security header overrides for static responses.
--- @param directory_id integer
--- @return prelive.http.MiddlewareHandler
function PreLiveServer:_apply_dir_security(directory_id)
  --- @async
  return function(req, res, donext)
    local entry = self._dirs[directory_id]
    local sec = entry and entry.security
    if sec and (sec.allow_same_origin_frame or sec.allow_svg_object) then
      if sec.allow_same_origin_frame then
        res.headers:set("X-Frame-Options", "SAMEORIGIN")
      end
      res.headers:set("Content-Security-Policy", build_dir_csp(sec))
    end
    donext(req, res)
  end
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

    local entry = self._dirs[id]
    local gen = entry and entry.generation or 0
    local reload_mode = entry and entry.reload_mode or "full"
    local morph_selector = entry and entry.morph_selector or "body"
    local inject_tag = string.format(
      '<script src="%s" data-dir-id="%d" data-gen="%d" data-reload-mode="%s" data-morph-selector="%s" defer></script>',
      RELOAD_JS_PATH,
      id,
      gen,
      util.escape_html(reload_mode),
      util.escape_html(morph_selector)
    )

    local lower_body = body:lower()
    for i = 1, #INJECT_POS_CANDIDATES do
      local start = lower_body:find(INJECT_POS_CANDIDATES[i], 1, true)
      if start then
        res.headers:set("Content-Length", tostring(#body + #inject_tag))
        return body:sub(1, start - 1) .. inject_tag .. body:sub(start)
      end
    end

    return body
  end
end

--- Create middleware to snapshot active root per request and track accessed files safely.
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
    local pre_entry = self._dirs[directory_id]
    if pre_entry then
      req._root_snapshot = pre_entry.serve_dir or dir
      req._root_rev = pre_entry.root_rev or 0
    end

    donext(req, res)

    local status_code = res:get_status()
    if track_status[status_code] then
      local entry = self._dirs[directory_id]
      if entry and entry.watcher then
        local active_dir = entry.serve_dir or dir
        if req._root_snapshot and req._root_snapshot ~= active_dir then
          return
        end
        local file = req._resolved_file
        if not file and vim.startswith(req.path, path) then
          local rel = "/" .. req.path:sub(#path + 1)
          local candidate = util.normalize_dir(vim.fs.joinpath(active_dir, rel))
          if util.relative_path(candidate, active_dir, false) then
            -- For 404 paths, only watch when parent directory exists (avoids unbounded nonexistent dir watches)
            local parent_stat = vim.uv.fs_stat(vim.fs.dirname(candidate))
            if parent_stat and parent_stat.type == "directory" then
              file = candidate
            end
          end
        end
        if file and util.relative_path(file, active_dir, false) then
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
  local host = self._host:find(":", 1, true) and not self._host:match("^%[.*%]$") and ("[" .. self._host .. "]")
    or self._host
  return string.format("http://%s:%d%s", host, self._instance:get_bound_port(), self:_get_serve_path(id))
end

return PreLiveServer

-- vim:ts=2:sts=2:sw=2:et:ai:si:sta:
