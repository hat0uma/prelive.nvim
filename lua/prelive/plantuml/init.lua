local config = require("prelive.config")
local fs_util = require("prelive.core.http.util.fs")
local log = require("prelive.core.log")
local md_parser = require("prelive.markdown.parser")
local template = require("prelive.plantuml.template")
local util = require("prelive.util")

local MAX_CACHE_ENTRIES = 64
local DEFAULT_DEBOUNCE_MS = 150

local function disk_fingerprint(stat)
  local sec = stat.mtime and stat.mtime.sec or 0
  local nsec = stat.mtime and stat.mtime.nsec or 0
  return string.format("disk:%d:%d:%d:%s", sec, nsec, stat.size, tostring(stat.ino or 0))
end

local function schedule_buf_timer(timers, bufnr, delay_ms, fn)
  local t = timers[bufnr]
  if not t or t:is_closing() then
    t = vim.uv.new_timer()
    timers[bufnr] = t
  else
    t:stop()
  end
  if not t then
    return
  end
  t:start(delay_ms, 0, vim.schedule_wrap(fn))
end

--- @class prelive.PlantumlService
--- @field _opts prelive.Config.Plantuml
--- @field _js_source table
--- @field _stdlib_source table
--- @field _buffers table<string, { bufnr: integer, tick: integer, modified: boolean, content: string, hash: string }>
--- @field _buf_paths table<integer, string>
--- @field _cache table<string, { fingerprint: string, raw: string, etag_base: string, last_access: integer }>
--- @field _access_seq integer
--- @field _augroup? integer
--- @field _debounce_timers table<integer, uv.uv_timer_t>
--- @field _on_buffer_change? fun(abs_path: string, is_saved: boolean)
--- @field _warned_invalid_js boolean
--- @field _warned_invalid_stdlib boolean
local PlantumlService = {}
PlantumlService.__index = PlantumlService

--- Create a new PlantumlService.
--- @param opts? { plantuml?: prelive.Config.Plantuml, on_buffer_change?: fun(abs_path: string, is_saved: boolean) }
--- @return prelive.PlantumlService
function PlantumlService:new(opts)
  opts = opts or {}
  local puml_opts = opts.plantuml or vim.deepcopy(config.defaults.plantuml)
  return setmetatable({
    _opts = puml_opts,
    _js_source = template.resolve_js_source(puml_opts.js),
    _stdlib_source = template.resolve_stdlib_source(puml_opts.js),
    _buffers = {},
    _buf_paths = {},
    _cache = {},
    _access_seq = 0,
    _augroup = nil,
    _debounce_timers = {},
    _on_buffer_change = opts.on_buffer_change,
    _warned_invalid_js = false,
    _warned_invalid_stdlib = false,
  }, self)
end

--- Return resolved JS runtime source descriptor.
--- @return table
function PlantumlService:get_js_source()
  return self._js_source
end

--- Return resolved stdlib source descriptor.
--- @return table
function PlantumlService:get_stdlib_source()
  return self._stdlib_source
end

--- Remove any stored buffer entry previously associated with `bufnr`.
--- @param bufnr integer
--- @param notify? boolean
function PlantumlService:_clear_buffer_entry(bufnr, notify)
  local prev_path = self._buf_paths[bufnr]
  if prev_path then
    local existing = self._buffers[prev_path]
    if existing and existing.bufnr == bufnr then
      self._buffers[prev_path] = nil
      self:invalidate(prev_path)
      if notify and self._on_buffer_change then
        self._on_buffer_change(prev_path, false)
      end
    end
    self._buf_paths[bufnr] = nil
  end
end

--- Push-sync a Neovim PlantUML buffer into the fast-event-safe in-memory store.
--- @param bufnr integer
--- @param notify boolean
--- @param is_saved? boolean
function PlantumlService:sync_buffer(bufnr, notify, is_saved)
  if not self._opts.live_buffer_sync then
    return
  end
  if not vim.api.nvim_buf_is_valid(bufnr) then
    return
  end
  local name = vim.api.nvim_buf_get_name(bufnr)
  if name == "" or not util.is_plantuml_file(name, self._opts.extensions) then
    self:_clear_buffer_entry(bufnr, true)
    return
  end

  local abs_path = util.normalize_dir(vim.uv.fs_realpath(name) or name)
  if self._buf_paths[bufnr] and self._buf_paths[bufnr] ~= abs_path then
    self:_clear_buffer_entry(bufnr, true)
  end

  local is_modified = vim.bo[bufnr].modified
  if is_modified then
    local tick = vim.api.nvim_buf_get_changedtick(bufnr)
    local previous = self._buffers[abs_path]
    if not notify and previous and previous.bufnr == bufnr and previous.tick == tick then
      return
    end
    local lines = vim.api.nvim_buf_get_lines(bufnr, 0, -1, false)
    local content = table.concat(lines, "\n")
    self._buffers[abs_path] = {
      bufnr = bufnr,
      tick = tick,
      modified = true,
      content = content,
      hash = md_parser.hash(content),
    }
    self._buf_paths[bufnr] = abs_path
    self:invalidate(abs_path)
  else
    if self._buf_paths[bufnr] then
      self:_clear_buffer_entry(bufnr, not notify)
    elseif is_saved then
      self:invalidate(abs_path)
    end
  end

  if notify and self._on_buffer_change then
    self._on_buffer_change(abs_path, is_saved == true)
  end
end

--- Attach Neovim autocmds for live unsaved PlantUML buffer sync.
function PlantumlService:attach_autocmds()
  if self._augroup or not self._opts.live_buffer_sync then
    return
  end
  local group_name = "PrelivePlantumlSync_" .. tostring(self):gsub("[^%w_]", "_")
  self._augroup = vim.api.nvim_create_augroup(group_name, { clear = true })
  local debounce_ms = self._opts.live_sync_debounce or DEFAULT_DEBOUNCE_MS

  local function debounced_sync(bufnr)
    schedule_buf_timer(self._debounce_timers, bufnr, debounce_ms, function()
      self:sync_buffer(bufnr, true, false)
    end)
  end

  local patterns = {}
  local seen_pat = {}
  local exts = self._opts.extensions or util.DEFAULT_PLANTUML_EXTENSIONS
  for i = 1, #exts do
    local clean = exts[i]:gsub("^%.", "")
    local pat = "*." .. clean:lower():gsub("%a", function(ch)
      return "[" .. ch .. ch:upper() .. "]"
    end)
    if not seen_pat[pat] then
      seen_pat[pat] = true
      patterns[#patterns + 1] = pat
    end
  end

  vim.api.nvim_create_autocmd({ "TextChanged", "TextChangedI" }, {
    group = self._augroup,
    pattern = patterns,
    callback = function(ev)
      debounced_sync(ev.buf)
    end,
  })

  vim.api.nvim_create_autocmd({ "BufEnter", "BufReadPost", "BufWritePost" }, {
    group = self._augroup,
    pattern = patterns,
    callback = function(ev)
      local is_saved = ev.event == "BufWritePost"
      if ev.event == "BufReadPost" and not self._buf_paths[ev.buf] then
        return
      end
      if is_saved then
        local t = self._debounce_timers[ev.buf]
        if t and not t:is_closing() then
          pcall(t.stop, t)
        end
      end
      self:sync_buffer(ev.buf, is_saved, is_saved)
    end,
  })

  vim.api.nvim_create_autocmd("BufFilePost", {
    group = self._augroup,
    callback = function(ev)
      self:sync_buffer(ev.buf, true, false)
    end,
  })

  vim.api.nvim_create_autocmd({ "BufUnload", "BufDelete" }, {
    group = self._augroup,
    callback = function(ev)
      util.safe_close(self._debounce_timers[ev.buf])
      self._debounce_timers[ev.buf] = nil
      self:_clear_buffer_entry(ev.buf, true)
    end,
  })

  for _, bufnr in ipairs(vim.api.nvim_list_bufs()) do
    if vim.api.nvim_buf_is_loaded(bufnr) then
      self:sync_buffer(bufnr, false, false)
    end
  end
end

function PlantumlService:invalidate(abs_path)
  local norm = util.normalize_dir(abs_path)
  local suffix = "\0" .. norm
  for k in pairs(self._cache) do
    if k == norm or vim.endswith(k, suffix) then
      self._cache[k] = nil
    end
  end
end

function PlantumlService:_evict_if_needed()
  local count, oldest_key, oldest_seq = 0, nil, math.huge
  for k, v in pairs(self._cache) do
    count = count + 1
    if v.last_access < oldest_seq then
      oldest_seq = v.last_access
      oldest_key = k
    end
  end
  if count >= MAX_CACHE_ENTRIES and oldest_key then
    self._cache[oldest_key] = nil
  end
end

--- Extension point for server-side backends (`cli` / `server`).
--- @param _raw string
--- @param _ctx table
--- @return string? svg
--- @return string? err_code
--- @return string? err_message
function PlantumlService:_render_server_side(_raw, _ctx)
  local backend = self._opts.backend or "js"
  return nil,
    "NOT_IMPLEMENTED",
    string.format("PlantUML backend '%s' is not implemented yet. Use backend = \"js\".", backend)
end

--- Create async provider function for `middleware/plantuml.lua`.
--- @param get_generation fun(dir_id: integer): integer
--- @return fun(abs_path: string, mode: "full"|"raw"|"svg", ctx: table): (string?, string?, string?, string?)
function PlantumlService:create_provider(get_generation)
  --- @async
  return function(abs_path, mode, ctx)
    abs_path = util.normalize_dir(abs_path)
    local buf_entry = self._opts.live_buffer_sync and self._buffers[abs_path] or nil
    if buf_entry and not buf_entry.modified then
      buf_entry = nil
    end

    local cache_key = (ctx.path_prefix or "") .. "\0" .. abs_path
    local cached = self._cache[cache_key]
    local raw, fingerprint, etag_base

    if buf_entry then
      raw = buf_entry.content
      fingerprint = string.format("buf:%d:%d", buf_entry.bufnr, buf_entry.tick)
      etag_base = buf_entry.hash
    else
      if cached then
        local pre_stat = fs_util.stat_async(abs_path)
        if pre_stat and pre_stat.type == "file" and cached.fingerprint == disk_fingerprint(pre_stat) then
          raw = cached.raw
          fingerprint = cached.fingerprint
          etag_base = cached.etag_base
        end
      end

      if not fingerprint then
        local fstat, err
        raw, fstat, err = fs_util.open_and_read_async(abs_path, {
          root_dir = ctx.root_dir,
          follow_symlinks = ctx.follow_symlinks,
        })
        if not raw or not fstat then
          return nil, nil, err, nil
        end
        fingerprint = disk_fingerprint(fstat)
        etag_base = md_parser.hash(raw)
        self:_evict_if_needed()
        cached = {
          fingerprint = fingerprint,
          raw = raw,
          etag_base = etag_base,
          last_access = 0,
        }
        self._cache[cache_key] = cached
      end
    end

    if cached and cached.fingerprint == fingerprint then
      self._access_seq = self._access_seq + 1
      cached.last_access = self._access_seq
    end

    local raw_etag = string.format('"%s:raw"', etag_base)
    if mode == "raw" then
      return raw, raw_etag, nil, nil
    end

    local backend = self._opts.backend or "js"
    if mode == "svg" then
      if backend == "js" then
        return nil, nil, "BAD_REQUEST", "Server-side SVG rendering is unavailable when backend = 'js'."
      end
      local svg, err_code, err_msg = self:_render_server_side(raw, ctx)
      if not svg then
        return nil, nil, err_code or "INTERNAL_SERVER_ERROR", err_msg
      end
      local theme_tag = ctx.dark and "dark" or "light"
      return svg, string.format('"%s:svg:%s:%s"', etag_base, backend, theme_tag), nil, nil
    end

    if self._js_source.invalid_url and not self._warned_invalid_js then
      self._warned_invalid_js = true
      local bad_url = self._js_source.invalid_url
      vim.schedule(function()
        log.warn(
          "Ignoring invalid or non-HTTPS plantuml.js.src '%s'; falling back to bundled offline @plantuml/core.",
          bad_url
        )
      end)
    end
    if self._stdlib_source.invalid_url and not self._warned_invalid_stdlib then
      self._warned_invalid_stdlib = true
      local bad_url = self._stdlib_source.invalid_url
      vim.schedule(function()
        log.warn("Ignoring invalid or non-HTTPS plantuml.js.stdlib_base '%s'; stdlib loading disabled.", bad_url)
      end)
    end

    local gen = ctx.generation or (get_generation and get_generation(ctx.directory_id)) or 0
    local basename = abs_path:match("([^/\\]+)$") or "PlantUML Preview"
    local req_path = ctx.request_path or ctx.path_prefix
    local doc_path = ctx.root_dir and util.relative_path(abs_path, ctx.root_dir, false) or nil

    local full_html = template.render_page({
      title = basename,
      events_url = string.format("/events/%d?gen=%d", ctx.directory_id, gen),
      source_url = req_path .. "?raw=1",
      svg_url = req_path .. "?render=svg",
      etag = raw_etag,
      theme = self._opts.theme,
      backend = backend,
      js_base = self._js_source.base_url,
      bundled_js = self._js_source.kind == "bundled",
      stdlib_base = self._stdlib_source.enabled and self._stdlib_source.base_url or "",
      allow_local_include = self._opts.js and self._opts.js.allow_local_include ~= false,
      max_svg_size = self._opts.max_svg_size,
      doc_path = doc_path,
      serve_prefix = ctx.path_prefix,
      initial_source = raw,
    })

    return full_html, string.format('"%s:full:%s"', etag_base, backend), nil, nil
  end
end

function PlantumlService:close()
  if self._augroup then
    pcall(vim.api.nvim_del_augroup_by_id, self._augroup)
    self._augroup = nil
  end
  for _, t in pairs(self._debounce_timers) do
    util.safe_close(t)
  end
  self._debounce_timers = {}
  self._buffers = {}
  self._buf_paths = {}
  self._cache = {}
end

return PlantumlService

-- vim:ts=2:sts=2:sw=2:et:ai:si:sta:
