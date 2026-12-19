local config = require("prelive.config")
local fs_util = require("prelive.core.http.util.fs")
local highlight = require("prelive.markdown.highlight")
local log = require("prelive.core.log")
local parser = require("prelive.markdown.parser")
local template = require("prelive.markdown.template")
local util = require("prelive.util")

local MAX_CACHE_ENTRIES = 64
local DEFAULT_DEBOUNCE_MS = 80
local DEFAULT_CURSOR_DEBOUNCE_MS = 50

--- Rewrite root-relative href/src (`/assets/...` or `/`) to include `path_prefix` (`/static/<id>/...`).
--- Uses `"/([^"]*)"` and skips protocol-relative `//` in the callback so bare `"/"` never consumes past its quote.
--- @param html string
--- @param path_prefix string
--- @return string
local function rewrite_root_relative_urls(html, path_prefix)
  local prefix = path_prefix:gsub("/$", "")
  local function rewrite_attr(attr)
    return function(sp, rel)
      if vim.startswith(rel, "/") then
        return string.format('%s%s="/%s"', sp, attr, rel)
      end
      if rel == "" then
        return string.format('%s%s="%s/"', sp, attr, prefix)
      end
      if vim.startswith("/" .. rel, path_prefix) or vim.startswith("/" .. rel, "/__prelive/") then
        return string.format('%s%s="/%s"', sp, attr, rel)
      end
      return string.format('%s%s="%s/%s"', sp, attr, prefix, rel)
    end
  end
  html = (html:gsub('([%s])href="/([^"]*)"', rewrite_attr("href")))
  html = (html:gsub('([%s])src="/([^"]*)"', rewrite_attr("src")))
  return html
end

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

--- @class prelive.MarkdownService
--- @field _opts prelive.Config.Markdown
--- @field _buffers table<string, { bufnr: integer, tick: integer, modified: boolean, content: string, hash: string }>
--- @field _cache table<string, { fingerprint: string, fragment: string, etag_base: string, last_access: integer }>
--- @field _access_seq integer
--- @field _augroup? integer
--- @field _debounce_timers table<integer, uv.uv_timer_t>
--- @field _cursor_timers table<integer, uv.uv_timer_t>
--- @field _last_cursor_line table<integer, integer>
--- @field _on_buffer_change? fun(abs_path: string, is_saved: boolean)
--- @field _on_cursor_move? fun(abs_path: string, line: integer)
local MarkdownService = {}
MarkdownService.__index = MarkdownService

--- Create a new MarkdownService.
--- @param opts? { markdown?: prelive.Config.Markdown, on_buffer_change?: fun(abs_path: string, is_saved: boolean), on_cursor_move?: fun(abs_path: string, line: integer) }
--- @return prelive.MarkdownService
function MarkdownService:new(opts)
  opts = opts or {}
  local md_opts = opts.markdown or vim.deepcopy(config.defaults.markdown)
  return setmetatable({
    _opts = md_opts,
    _mermaid_source = template.resolve_mermaid_source(md_opts.mermaid),
    _buffers = {},
    _buf_paths = {},
    _cache = {},
    _access_seq = 0,
    _augroup = nil,
    _debounce_timers = {},
    _cursor_timers = {},
    _last_cursor_line = {},
    _on_buffer_change = opts.on_buffer_change,
    _on_cursor_move = opts.on_cursor_move,
  }, self)
end

--- Expose parser.render for direct use / tests.
--- @param text string
--- @param opts? prelive.markdown.Options
--- @return string
function MarkdownService.render(text, opts)
  return parser.render(text, opts)
end

--- Remove any stored buffer entry previously associated with `bufnr`.
--- @param bufnr integer
--- @param notify? boolean
function MarkdownService:_clear_buffer_entry(bufnr, notify)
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

--- Push-sync a Neovim buffer into the fast-event-safe in-memory store.
--- @param bufnr integer
--- @param notify boolean
--- @param is_saved? boolean
function MarkdownService:sync_buffer(bufnr, notify, is_saved)
  if not self._opts.live_buffer_sync then
    return
  end
  if not vim.api.nvim_buf_is_valid(bufnr) then
    return
  end
  local name = vim.api.nvim_buf_get_name(bufnr)
  if name == "" or not util.is_markdown_file(name, self._opts.extensions) then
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
      hash = parser.hash(content),
    }
    self._buf_paths[bufnr] = abs_path
    self:invalidate(abs_path)
  else
    -- Clean buffer: drop in-memory snapshot so disk remains authoritative (picks up external edits)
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

--- Attach Neovim autocmds for live unsaved buffer sync and cursor-line scroll sync.
function MarkdownService:attach_autocmds()
  if self._augroup or not self._opts.live_buffer_sync then
    return
  end
  local group_name = "PreliveMarkdownSync_" .. tostring(self):gsub("[^%w_]", "_")
  self._augroup = vim.api.nvim_create_augroup(group_name, { clear = true })
  local debounce_ms = self._opts.live_sync_debounce or DEFAULT_DEBOUNCE_MS

  local function debounced_sync(bufnr)
    schedule_buf_timer(self._debounce_timers, bufnr, debounce_ms, function()
      self:sync_buffer(bufnr, true, false)
    end)
  end

  local function debounced_cursor(bufnr)
    if not self._opts.sync_scroll or not self._on_cursor_move then
      return
    end
    schedule_buf_timer(self._cursor_timers, bufnr, DEFAULT_CURSOR_DEBOUNCE_MS, function()
      if not vim.api.nvim_buf_is_valid(bufnr) or vim.api.nvim_get_current_buf() ~= bufnr then
        return
      end
      local name = vim.api.nvim_buf_get_name(bufnr)
      if name == "" or not util.is_markdown_file(name, self._opts.extensions) then
        return
      end
      local line = vim.api.nvim_win_get_cursor(0)[1]
      if self._last_cursor_line[bufnr] == line then
        return
      end
      self._last_cursor_line[bufnr] = line
      local abs_path = util.normalize_dir(vim.uv.fs_realpath(name) or name)
      self._on_cursor_move(abs_path, line)
    end)
  end

  local patterns = {}
  local seen_pat = {}
  local exts = self._opts.extensions or util.DEFAULT_MARKDOWN_EXTENSIONS
  for i = 1, #exts do
    local clean = exts[i]:gsub("^%.", "")
    -- One pattern per extension avoids duplicate callbacks on case-insensitive hosts.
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
      -- BufUnload normally drops the snapshot before :edit! reads the file.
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

  -- Unfiltered BufFilePost so renaming a modified .md buffer to a non-Markdown extension clears its old snapshot
  vim.api.nvim_create_autocmd("BufFilePost", {
    group = self._augroup,
    callback = function(ev)
      self._last_cursor_line[ev.buf] = nil
      self:sync_buffer(ev.buf, true, false)
    end,
  })

  if self._opts.sync_scroll then
    vim.api.nvim_create_autocmd({ "CursorMoved", "CursorMovedI" }, {
      group = self._augroup,
      pattern = patterns,
      callback = function(ev)
        debounced_cursor(ev.buf)
      end,
    })
  end

  vim.api.nvim_create_autocmd({ "BufUnload", "BufDelete" }, {
    group = self._augroup,
    callback = function(ev)
      util.safe_close(self._debounce_timers[ev.buf], self._cursor_timers[ev.buf])
      self._debounce_timers[ev.buf] = nil
      self._cursor_timers[ev.buf] = nil
      self._last_cursor_line[ev.buf] = nil
      self:_clear_buffer_entry(ev.buf, true)
    end,
  })

  -- Initial sync for already-loaded Markdown buffers
  for _, bufnr in ipairs(vim.api.nvim_list_bufs()) do
    if vim.api.nvim_buf_is_loaded(bufnr) then
      self:sync_buffer(bufnr, false, false)
    end
  end
end

function MarkdownService:invalidate(abs_path)
  local norm = util.normalize_dir(abs_path)
  local suffix = "\0" .. norm
  for k in pairs(self._cache) do
    if k == norm or vim.endswith(k, suffix) then
      self._cache[k] = nil
    end
  end
end

function MarkdownService:_evict_if_needed()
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

--- Create async provider function for `middleware/markdown.lua`.
--- @param get_generation fun(dir_id: integer): integer
--- @return fun(abs_path: string, mode: "full"|"fragment"|"raw", ctx: { path_prefix: string, directory_id: integer, request_path: string }): (string?, string?, string?)
function MarkdownService:create_provider(get_generation)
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
      -- Fast path: avoid full disk read & hash when cached rendered fragment matches current stat fingerprint
      if mode ~= "raw" and cached then
        local pre_stat = fs_util.stat_async(abs_path)
        if pre_stat and pre_stat.type == "file" and cached.fingerprint == disk_fingerprint(pre_stat) then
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
          return nil, nil, err
        end
        fingerprint = disk_fingerprint(fstat)
        etag_base = parser.hash(raw)
      end
    end

    if mode == "raw" then
      return raw, string.format('"%s:raw"', etag_base), nil
    end

    if not cached or cached.fingerprint ~= fingerprint then
      self:_evict_if_needed()
      local rendered = parser.render(raw, {
        allow_html = self._opts.allow_raw_html,
        source_line = true,
        heading_ids = true,
        highlight_code = self._opts.highlight ~= false and highlight.highlight_async or nil,
        mermaid = self._mermaid_source.enabled,
      })
      rendered = rewrite_root_relative_urls(rendered, ctx.path_prefix)
      cached = {
        fingerprint = fingerprint,
        fragment = rendered,
        etag_base = etag_base,
        last_access = 0,
      }
      self._cache[cache_key] = cached
    end

    self._access_seq = self._access_seq + 1
    cached.last_access = self._access_seq

    local frag_etag = string.format('"%s:frag"', cached.etag_base)
    if mode == "fragment" then
      return cached.fragment, frag_etag, nil
    end

    local gen = ctx.generation or (get_generation and get_generation(ctx.directory_id)) or 0
    local basename = abs_path:match("([^/\\]+)$") or "Markdown Preview"
    local req_path = ctx.request_path or ctx.path_prefix
    if self._mermaid_source.invalid_url and not self._warned_insecure_mermaid then
      self._warned_insecure_mermaid = true
      local bad_url = self._mermaid_source.invalid_url
      vim.schedule(function()
        log.warn(
          "Ignoring invalid or non-HTTPS mermaid.src URL '%s'; falling back to bundled offline Mermaid.",
          bad_url
        )
      end)
    end

    local doc_path = ctx.root_dir and util.relative_path(abs_path, ctx.root_dir, false) or nil
    local full_html = template.render_page({
      title = basename,
      body_html = cached.fragment,
      events_url = string.format("/events/%d?gen=%d", ctx.directory_id, gen),
      fragment_url = req_path .. "?fragment=1",
      etag = frag_etag,
      theme = self._opts.theme,
      sync_scroll = self._opts.sync_scroll,
      mermaid_src = self._mermaid_source.url,
      bundled_mermaid = self._mermaid_source.kind == "bundled",
      mermaid_theme = self._opts.mermaid and self._opts.mermaid.theme,
      doc_path = doc_path,
    })

    return full_html, string.format('"%s:full"', cached.etag_base), nil
  end
end

function MarkdownService:close()
  if self._augroup then
    pcall(vim.api.nvim_del_augroup_by_id, self._augroup)
    self._augroup = nil
  end
  for _, t in pairs(self._debounce_timers) do
    util.safe_close(t)
  end
  for _, t in pairs(self._cursor_timers) do
    util.safe_close(t)
  end
  self._debounce_timers = {}
  self._cursor_timers = {}
  self._last_cursor_line = {}
  self._buffers = {}
  self._buf_paths = {}
  self._cache = {}
end

return MarkdownService

-- vim:ts=2:sts=2:sw=2:et:ai:si:sta:
