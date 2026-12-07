local highlight = require("prelive.markdown.highlight")
local log = require("prelive.core.log")
local parser = require("prelive.markdown.parser")
local template = require("prelive.markdown.template")
local util = require("prelive.util")

local MAX_CACHE_ENTRIES = 64
local DEFAULT_DEBOUNCE_MS = 80
local DEFAULT_CURSOR_DEBOUNCE_MS = 50

--- Rewrite root-relative href/src (`/assets/...`) to include `path_prefix` (`/static/<id>/...`).
--- Uses separate `href` and `src` patterns because Lua patterns do not support `|` alternation.
--- @param html string
--- @param path_prefix string
--- @return string
local function rewrite_root_relative_urls(html, path_prefix)
  local prefix = path_prefix:gsub("/$", "")
  local function rewrite_attr(attr)
    return function(sp, rel)
      if vim.startswith("/" .. rel, path_prefix) or vim.startswith("/" .. rel, "/__prelive/") then
        return string.format('%s%s="/%s"', sp, attr, rel)
      end
      return string.format('%s%s="%s/%s"', sp, attr, prefix, rel)
    end
  end
  html = (html:gsub('([%s])href="/([^/][^"]*)"', rewrite_attr("href")))
  html = (html:gsub('([%s])src="/([^/][^"]*)"', rewrite_attr("src")))
  return html
end

local function safe_close_timer(timer)
  if timer and not timer:is_closing() then
    pcall(function()
      timer:stop()
    end)
    timer:close()
  end
end

--- @async Read a file from disk asynchronously in chunks with handle-bound metadata and containment check.
--- @param abs_path string
--- @param root_dir? string
--- @param follow_symlinks? boolean
--- @return string? raw
--- @return string? fingerprint
--- @return string? err
local function read_disk_async(abs_path, root_dir, follow_symlinks)
  local thread = coroutine.running()
  vim.uv.fs_open(abs_path, "r", 438, function(_, fd)
    coroutine.resume(thread, fd)
  end)
  local fd = coroutine.yield() --- @type integer?
  if type(fd) ~= "number" then
    return nil, nil, "NOT_FOUND"
  end

  vim.uv.fs_fstat(fd, function(_, stat)
    coroutine.resume(thread, stat)
  end)
  local stat = coroutine.yield() --- @type uv.fs_stat.result?
  if not stat or stat.type ~= "file" then
    vim.uv.fs_close(fd, function() end)
    return nil, nil, "NOT_FOUND"
  end

  if root_dir and not follow_symlinks then
    vim.uv.fs_realpath(abs_path, function(_, real_after)
      coroutine.resume(thread, real_after)
    end)
    local real_after = coroutine.yield() --- @type string?
    local post_stat = nil
    if real_after then
      vim.uv.fs_stat(real_after, function(_, st)
        coroutine.resume(thread, st)
      end)
      post_stat = coroutine.yield()
    end
    if
      not real_after
      or not util.relative_path(util.normalize_dir(real_after), root_dir, true)
      or (post_stat and stat.ino and post_stat.ino and (post_stat.ino ~= stat.ino or post_stat.dev ~= stat.dev))
    then
      vim.uv.fs_close(fd, function() end)
      return nil, nil, "FORBIDDEN"
    end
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
      return nil, nil, "IO_ERROR"
    end
    if #data == 0 then
      break
    end
    chunks[#chunks + 1] = data
    offset = offset + #data
  end
  vim.uv.fs_close(fd, function() end)

  local raw = #chunks == 1 and chunks[1] or table.concat(chunks)
  local sec = stat.mtime and stat.mtime.sec or 0
  local nsec = stat.mtime and stat.mtime.nsec or 0
  local fp = string.format("disk:%d:%d:%d:%s", sec, nsec, stat.size, tostring(stat.ino or 0))
  return raw, fp, nil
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
  return setmetatable({
    _opts = opts.markdown or {
      enabled = true,
      extensions = { "md", "markdown", "mkd" },
      live_buffer_sync = true,
      live_sync_debounce = DEFAULT_DEBOUNCE_MS,
      theme = "auto",
      allow_raw_html = false,
      allow_remote_images = true,
      sync_scroll = true,
      highlight = true,
      mermaid = { enabled = true, src = nil },
    },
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
function MarkdownService:_clear_buffer_entry(bufnr)
  local prev_path = self._buf_paths[bufnr]
  if prev_path then
    local existing = self._buffers[prev_path]
    if existing and existing.bufnr == bufnr then
      self._buffers[prev_path] = nil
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
    self:_clear_buffer_entry(bufnr)
    return
  end

  local abs_path = util.normalize_dir(vim.uv.fs_realpath(name) or name)
  if self._buf_paths[bufnr] and self._buf_paths[bufnr] ~= abs_path then
    self:_clear_buffer_entry(bufnr)
  end

  local is_modified = vim.bo[bufnr].modified
  if is_modified then
    local lines = vim.api.nvim_buf_get_lines(bufnr, 0, -1, false)
    local content = table.concat(lines, "\n")
    local tick = vim.api.nvim_buf_get_changedtick(bufnr)
    self._buffers[abs_path] = {
      bufnr = bufnr,
      tick = tick,
      modified = true,
      content = content,
      hash = parser.hash(content),
    }
    self._buf_paths[bufnr] = abs_path
  else
    -- Clean buffer: drop in-memory snapshot so disk remains authoritative (picks up external edits)
    self:_clear_buffer_entry(bufnr)
  end
  self:invalidate(abs_path)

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
    local t = self._debounce_timers[bufnr]
    if t and not t:is_closing() then
      t:stop()
    else
      t = vim.uv.new_timer()
      self._debounce_timers[bufnr] = t
    end
    if not t then
      return
    end
    t:start(
      debounce_ms,
      0,
      vim.schedule_wrap(function()
        safe_close_timer(t)
        self._debounce_timers[bufnr] = nil
        self:sync_buffer(bufnr, true, false)
      end)
    )
  end

  local function debounced_cursor(bufnr)
    if not self._opts.sync_scroll or not self._on_cursor_move then
      return
    end
    local t = self._cursor_timers[bufnr]
    if t and not t:is_closing() then
      t:stop()
    else
      t = vim.uv.new_timer()
      self._cursor_timers[bufnr] = t
    end
    if not t then
      return
    end
    t:start(
      DEFAULT_CURSOR_DEBOUNCE_MS,
      0,
      vim.schedule_wrap(function()
        safe_close_timer(t)
        self._cursor_timers[bufnr] = nil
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
    )
  end

  local patterns = {}
  local seen_pat = {}
  local exts = self._opts.extensions or { "md", "markdown", "mkd" }
  for i = 1, #exts do
    local clean = exts[i]:gsub("^%.", "")
    for _, variant in ipairs({ clean:lower(), clean:upper() }) do
      local pat = "*." .. variant
      if not seen_pat[pat] then
        seen_pat[pat] = true
        patterns[#patterns + 1] = pat
      end
    end
  end

  vim.api.nvim_create_autocmd({ "TextChanged", "TextChangedI" }, {
    group = self._augroup,
    pattern = patterns,
    callback = function(ev)
      debounced_sync(ev.buf)
    end,
  })

  vim.api.nvim_create_autocmd({ "BufEnter", "BufWritePost", "BufFilePost" }, {
    group = self._augroup,
    pattern = patterns,
    callback = function(ev)
      local is_saved = ev.event == "BufWritePost"
      if is_saved then
        safe_close_timer(self._debounce_timers[ev.buf])
        self._debounce_timers[ev.buf] = nil
      end
      self:sync_buffer(ev.buf, is_saved, is_saved)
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
      safe_close_timer(self._debounce_timers[ev.buf])
      safe_close_timer(self._cursor_timers[ev.buf])
      self._debounce_timers[ev.buf] = nil
      self._cursor_timers[ev.buf] = nil
      self._last_cursor_line[ev.buf] = nil
      local prev = self._buf_paths[ev.buf]
      self:_clear_buffer_entry(ev.buf)
      if prev then
        self:invalidate(prev)
      end
      local buf_name = vim.api.nvim_buf_is_valid(ev.buf) and vim.api.nvim_buf_get_name(ev.buf) or (ev.file or "")
      if buf_name ~= "" then
        local abs_path = util.normalize_dir(vim.uv.fs_realpath(buf_name) or buf_name)
        self._buffers[abs_path] = nil
        self:invalidate(abs_path)
      end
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

    local raw, fingerprint, etag_base
    if buf_entry then
      raw = buf_entry.content
      fingerprint = string.format("buf:%d:%d", buf_entry.bufnr, buf_entry.tick)
      etag_base = buf_entry.hash
    else
      local err
      raw, fingerprint, err = read_disk_async(abs_path, ctx.root_dir, ctx.follow_symlinks)
      if not raw then
        return nil, nil, err
      end
      etag_base = parser.hash(raw)
    end

    if mode == "raw" then
      return raw, string.format('"%s:raw"', etag_base), nil
    end

    local cache_key = (ctx.path_prefix or "") .. "\0" .. abs_path
    local cached = self._cache[cache_key]
    if not cached or cached.fingerprint ~= fingerprint then
      self:_evict_if_needed()
      local mermaid_enabled = self._opts.mermaid and self._opts.mermaid.enabled ~= false
      local rendered = parser.render(raw, {
        allow_html = self._opts.allow_raw_html == true,
        source_line = true,
        heading_ids = true,
        highlight_code = self._opts.highlight ~= false and highlight.highlight_async or nil,
        mermaid = mermaid_enabled,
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

    local gen = get_generation and get_generation(ctx.directory_id) or 0
    local basename = abs_path:match("([^/\\]+)$") or "Markdown Preview"
    local req_path = ctx.request_path or ctx.path_prefix
    local mermaid_src = nil
    if self._opts.mermaid and self._opts.mermaid.enabled ~= false then
      local configured = self._opts.mermaid.src
      if type(configured) == "string" and configured ~= "" then
        if template.extract_https_origin(configured) then
          mermaid_src = configured
        elseif configured:match("^[%a][%w%+%-%.]*://") or configured:match("^https://") then
          if not self._warned_insecure_mermaid then
            self._warned_insecure_mermaid = true
            vim.schedule(function()
              log.warn(
                "Ignoring invalid or non-HTTPS mermaid.src URL '%s'; falling back to bundled offline Mermaid.",
                configured
              )
            end)
          end
          mermaid_src = template.MERMAID_JS_PATH
        else
          mermaid_src = template.MERMAID_JS_PATH
        end
      else
        mermaid_src = template.MERMAID_JS_PATH
      end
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
      mermaid_src = mermaid_src,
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
    safe_close_timer(t)
  end
  for _, t in pairs(self._cursor_timers) do
    safe_close_timer(t)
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
