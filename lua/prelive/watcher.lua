--- Hybrid file watcher: parent-directory `fs_event` with adaptive polling fallback,
--- debouncing, sub-second `mtime.nsec`/`ino` checks, and safe lifecycle management.

local util = require("prelive.util")

local DEFAULT_MIN_INTERVAL = 150
local DEFAULT_MAX_INTERVAL = 1000
local DEFAULT_DEBOUNCE_MS = 50
local MAX_MISSING_TICKS = 50
local DEFAULT_MAX_WATCH_FILES = 512
local DEFAULT_MAX_MISSING_FILES = 64

--- @class prelive.WatcherOpts
--- @field mode? "hybrid" | "poll"
--- @field interval? integer
--- @field max_interval? integer
--- @field debounce_ms? integer
--- @field max_files? integer
--- @field max_missing_files? integer

--- @class prelive.WatchEntry
--- @field stat? uv.fs_stat.result
--- @field in_flight boolean
--- @field initialized boolean
--- @field recheck boolean
--- @field missing_ticks integer
--- @field order integer
--- @field dir string
--- @field basename string

--- @class prelive.Watcher
--- @field _mode "hybrid" | "poll"
--- @field _interval integer
--- @field _max_interval integer
--- @field _current_interval integer
--- @field _debounce_ms integer
--- @field _max_files integer
--- @field _max_missing_files integer
--- @field _order_seq integer
--- @field _revision integer
--- @field _timer uv.uv_timer_t?
--- @field _debounce_timer uv.uv_timer_t?
--- @field _watch_files table<string, prelive.WatchEntry>
--- @field _dir_handles table<string, { handle: uv.uv_fs_event_t, refcount: integer }>
--- @field _poll_fallback_files table<string, boolean>
--- @field _pending_changes table<string, boolean>
--- @field _callback? fun(path: string, changed_files: string[])
--- @field _closed boolean
--- @field _watching boolean
--- @field _suppress_until table<string, integer>
local Watcher = {}
Watcher.__index = Watcher

local safe_close = util.safe_close

--- Create a new prelive.Watcher.
--- Backward-compatible with `Watcher:new(interval)` and also accepts `Watcher:new(opts)` or `Watcher:new(interval, opts)`.
--- @param interval_or_opts? integer | prelive.WatcherOpts
--- @param extra_opts? prelive.WatcherOpts
--- @return prelive.Watcher
function Watcher:new(interval_or_opts, extra_opts)
  local opts = {}
  if type(interval_or_opts) == "number" then
    opts.interval = interval_or_opts
    if type(extra_opts) == "table" then
      opts = vim.tbl_extend("force", opts, extra_opts)
    end
  elseif type(interval_or_opts) == "table" then
    opts = vim.tbl_extend("force", {}, interval_or_opts)
  elseif interval_or_opts ~= nil then
    util.validate("interval", interval_or_opts, "number", true, "integer")
  end

  local interval = opts.interval or DEFAULT_MIN_INTERVAL
  local max_interval = math.max(interval, opts.max_interval or DEFAULT_MAX_INTERVAL)

  return setmetatable({
    _mode = opts.mode or "hybrid",
    _interval = interval,
    _max_interval = max_interval,
    _current_interval = interval,
    _debounce_ms = opts.debounce_ms or opts.debounce or DEFAULT_DEBOUNCE_MS,
    _max_files = opts.max_files or DEFAULT_MAX_WATCH_FILES,
    _max_missing_files = opts.max_missing_files or DEFAULT_MAX_MISSING_FILES,
    _order_seq = 0,
    _revision = 0,
    _timer = vim.uv.new_timer(),
    _debounce_timer = vim.uv.new_timer(),
    _watch_files = {},
    _dir_handles = {},
    _poll_fallback_files = {},
    _pending_changes = {},
    _callback = nil,
    _closed = false,
    _watching = false,
    _suppress_until = {},
  }, self)
end

--- Start watching files.
--- `callback(primary_file, all_changed_files)` is invoked on the Neovim main loop.
--- @param callback fun(path: string, changed_files: string[])
function Watcher:watch(callback)
  if self._closed or self._watching then
    return
  end
  self._watching = true
  self._callback = callback

  if self._mode == "poll" or next(self._poll_fallback_files) ~= nil then
    self:_schedule_next_poll(true)
  end
end

--- Temporarily suppress watcher notifications for a file (e.g. right after BufWritePost).
--- @param file string
--- @param duration_ms integer
function Watcher:suppress(file, duration_ms)
  if self._closed then
    return
  end
  local norm = util.normalize_dir(file)
  self._suppress_until[norm] = vim.uv.hrtime() + (duration_ms * 1e6)
end

--- Evict oldest watched entries when total or missing entry limits are exceeded.
--- @param only_missing boolean
--- @param limit integer
--- @param protect_file? string Optional path excluded from eviction (e.g. a file that just triggered a change).
function Watcher:_evict_excess(only_missing, limit, protect_file)
  local count = 0
  local oldest_file, oldest_order = nil, math.huge
  local oldest_missing_file, oldest_missing_order = nil, math.huge
  for f, entry in pairs(self._watch_files) do
    local is_missing = entry.initialized and entry.stat == nil
    if not only_missing or is_missing then
      count = count + 1
      if f ~= protect_file then
        if entry.order < oldest_order then
          oldest_order = entry.order
          oldest_file = f
        end
        if is_missing and entry.order < oldest_missing_order then
          oldest_missing_order = entry.order
          oldest_missing_file = f
        end
      end
    end
  end
  if count >= limit then
    local victim = oldest_missing_file or oldest_file
    if victim then
      self:remove_watch_file(victim, true)
    end
  end
end

--- Add a file to watch.
--- @param file string
function Watcher:add_watch_file(file)
  util.validate("file", file, "string", false)
  if self._closed then
    return
  end

  file = util.normalize_dir(file)
  local existing = self._watch_files[file]
  if existing then
    self._order_seq = self._order_seq + 1
    existing.order = self._order_seq
    return
  end

  self:_evict_excess(false, self._max_files)

  local dir = vim.fs.dirname(file)
  local basename = vim.fs.basename(file)
  self._order_seq = self._order_seq + 1
  local entry = {
    stat = nil,
    in_flight = true,
    initialized = false,
    recheck = false,
    missing_ticks = 0,
    order = self._order_seq,
    dir = dir,
    basename = basename,
  }
  -- Register synchronously before async fs_stat to prevent duplicate registration race
  self._watch_files[file] = entry

  vim.uv.fs_stat(file, function(_, stat)
    if self._closed or self._watch_files[file] ~= entry then
      return
    end
    entry.stat = stat
    entry.in_flight = false
    entry.initialized = true
    if stat == nil then
      self:_evict_excess(true, self._max_missing_files + 1)
    end
    if entry.recheck and self._watch_files[file] == entry then
      entry.recheck = false
      self:_check_file(file, entry, false)
    end
  end)

  if self._mode == "hybrid" then
    local ok = self:_ensure_dir_watch(dir)
    if not ok then
      self._poll_fallback_files[file] = true
      if self._watching then
        self:_schedule_next_poll(false)
      end
    end
  else
    self._poll_fallback_files[file] = true
    if self._watching then
      self:_schedule_next_poll(false)
    end
  end
end

--- Remove a file from watch list and release unused directory handles.
--- @param file string
--- @param keep_pending? boolean When true (capacity eviction), preserve any already-queued change notification.
function Watcher:remove_watch_file(file, keep_pending)
  file = util.normalize_dir(file)
  local entry = self._watch_files[file]
  if not entry then
    return
  end
  self._watch_files[file] = nil
  self._poll_fallback_files[file] = nil
  if not keep_pending then
    self._pending_changes[file] = nil
  end
  self._suppress_until[file] = nil

  local dh = self._dir_handles[entry.dir]
  if dh then
    dh.refcount = dh.refcount - 1
    if dh.refcount <= 0 then
      safe_close(dh.handle)
      self._dir_handles[entry.dir] = nil
    end
  end
end

--- Attach a single `fs_event` handle per parent directory.
--- @param dir string
--- @return boolean
function Watcher:_ensure_dir_watch(dir)
  local existing = self._dir_handles[dir]
  if existing then
    existing.refcount = existing.refcount + 1
    return true
  end

  local handle = vim.uv.new_fs_event()
  if not handle then
    return false
  end

  local ok = handle:start(dir, {}, function(err, filename)
    if self._closed then
      return
    end
    if err then
      self:_fallback_dir_to_poll(dir)
      return
    end

    if filename then
      local target = util.normalize_dir(vim.fs.joinpath(dir, filename))
      local entry = self._watch_files[target]
      if entry then
        self:_check_file(target, entry, false)
      end
    else
      for f, entry in pairs(self._watch_files) do
        if entry.dir == dir then
          self:_check_file(f, entry, false)
        end
      end
    end
  end)

  if not ok then
    safe_close(handle)
    return false
  end

  self._dir_handles[dir] = { handle = handle, refcount = 1 }
  return true
end

function Watcher:_fallback_dir_to_poll(dir)
  local dh = self._dir_handles[dir]
  if dh then
    safe_close(dh.handle)
    self._dir_handles[dir] = nil
  end
  for f, entry in pairs(self._watch_files) do
    if entry.dir == dir then
      self._poll_fallback_files[f] = true
    end
  end
  if self._watching then
    self:_schedule_next_poll(true)
  end
end

function Watcher:_schedule_next_poll(reset)
  if self._closed or not self._timer or self._timer:is_closing() then
    return
  end
  if reset then
    self._current_interval = self._interval
  end
  self._timer:stop()
  -- Uses configured `_current_interval` (honoring `self._interval`) directly in libuv loop
  self._timer:start(self._current_interval, 0, function()
    if self._closed then
      return
    end
    self:_on_poll_tick()
  end)
end

function Watcher:_on_poll_tick()
  local targets = self._mode == "poll" and self._watch_files or self._poll_fallback_files
  local has_any = false

  for file, _ in pairs(targets) do
    local entry = self._watch_files[file]
    if entry then
      has_any = true
      self:_check_file(file, entry, true)
    end
  end

  if not has_any then
    return
  end

  self._current_interval = math.min(self._max_interval, math.floor(self._current_interval * 1.5))
  self:_schedule_next_poll(false)
end

function Watcher:_check_file(file, entry, _is_poll)
  if entry.in_flight or not entry.initialized then
    entry.recheck = true
    return
  end
  entry.in_flight = true
  entry.recheck = false

  vim.uv.fs_stat(file, function(_, stat)
    if self._closed or self._watch_files[file] ~= entry then
      return
    end
    entry.in_flight = false

    if stat == nil then
      entry.missing_ticks = entry.missing_ticks + 1
      if entry.stat ~= nil then
        entry.stat = nil
        self._order_seq = self._order_seq + 1
        entry.order = self._order_seq
        self:_evict_excess(true, self._max_missing_files + 1, file)
        self:_enqueue_change(file)
      elseif entry.missing_ticks >= MAX_MISSING_TICKS then
        self:remove_watch_file(file)
        return
      end
    else
      entry.missing_ticks = 0
      if self:_is_modified(entry.stat, stat) then
        entry.stat = stat
        self:_enqueue_change(file)
      end
    end

    if entry.recheck and self._watch_files[file] == entry then
      entry.recheck = false
      self:_check_file(file, entry, false)
    end
  end)
end

function Watcher:_enqueue_change(file)
  local deadline = self._suppress_until[file]
  if deadline then
    if vim.uv.hrtime() < deadline then
      return
    end
    self._suppress_until[file] = nil
  end

  self._current_interval = self._interval
  self._pending_changes[file] = true

  if not self._debounce_timer or self._debounce_timer:is_closing() then
    return
  end
  local rev = self._revision
  self._debounce_timer:stop()
  self._debounce_timer:start(self._debounce_ms, 0, function()
    if self._closed or self._revision ~= rev then
      return
    end
    local changed = {}
    for f, _ in pairs(self._pending_changes) do
      changed[#changed + 1] = f
    end
    self._pending_changes = {}

    if #changed > 0 and self._callback then
      local cb = self._callback
      vim.schedule(function()
        if not self._closed and self._revision == rev then
          cb(changed[1], changed)
        end
      end)
    end
  end)
end

--- Clear all watched files and directory handles without stopping the watcher.
function Watcher:clear()
  self._revision = self._revision + 1
  self._watch_files = {}
  self._poll_fallback_files = {}
  self._pending_changes = {}
  self._suppress_until = {}

  if self._timer and not self._timer:is_closing() then
    pcall(function()
      self._timer:stop()
    end)
  end
  if self._debounce_timer and not self._debounce_timer:is_closing() then
    pcall(function()
      self._debounce_timer:stop()
    end)
  end

  for _, dh in pairs(self._dir_handles) do
    safe_close(dh.handle)
  end
  self._dir_handles = {}
end

--- Close all handles idempotently and prevent any late callbacks from firing.
function Watcher:close()
  if self._closed then
    return
  end
  self._closed = true
  self._watching = false
  self._callback = nil
  self._watch_files = {}
  self._poll_fallback_files = {}
  self._pending_changes = {}
  self._suppress_until = {}

  safe_close(self._timer)
  safe_close(self._debounce_timer)
  self._timer = nil
  self._debounce_timer = nil

  for _, dh in pairs(self._dir_handles) do
    safe_close(dh.handle)
  end
  self._dir_handles = {}
end

--- Check if the file is modified, created, or removed (with nanosecond and inode precision).
--- @param prev_stat? uv.fs_stat.result
--- @param current_stat? uv.fs_stat.result
--- @return boolean
function Watcher:_is_modified(prev_stat, current_stat)
  if not prev_stat then
    return current_stat ~= nil
  end
  if not current_stat then
    return prev_stat ~= nil
  end

  local prev_nsec = prev_stat.mtime and prev_stat.mtime.nsec or 0
  local curr_nsec = current_stat.mtime and current_stat.mtime.nsec or 0
  return prev_stat.mtime.sec ~= current_stat.mtime.sec
    or prev_nsec ~= curr_nsec
    or prev_stat.size ~= current_stat.size
    or prev_stat.ino ~= current_stat.ino
end

return Watcher

-- vim:ts=2:sts=2:sw=2:et:ai:si:sta:
